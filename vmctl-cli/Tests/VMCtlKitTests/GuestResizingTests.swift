#if os(macOS)
import XCTest
@testable import VMCtlKit

final class GuestResizingTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 0)
    private var resizing = GuestResizing()

    override func setUp() {
        resizing = GuestResizing()
        guest(1280, 800, after: 0)
    }

    private func offer(_ width: Int, _ height: Int, after seconds: Double) {
        resizing.offered(CGSize(width: width, height: height), at: start + seconds)
    }

    private func guest(_ width: Int, _ height: Int, after seconds: Double) {
        resizing.guestChanged(to: CGSize(width: width, height: height), at: start + seconds)
    }

    func testGuestThatTakesTheWindowsSizeFollows() {
        offer(1501, 903, after: 20)
        guest(1496, 903, after: 21)
        XCTAssertTrue(resizing.guestFollows)
        // A restart shows other sizes
        guest(720, 400, after: 60)
        guest(640, 480, after: 61)
        XCTAssertTrue(resizing.guestFollows)
    }

    func testAnswerToAnEarlierSizeCounts() {
        offer(1500, 900, after: 20)
        offer(1600, 1000, after: 21)
        guest(1500, 900, after: 21.5)
        XCTAssertTrue(resizing.guestFollows)
    }

    /// Windows: the window was resized, then a resolution set in the guest
    func testGuestWithASizeOfItsOwnDoesNotFollow() {
        offer(1500, 900, after: 20)
        guest(1920, 1080, after: 25)
        XCTAssertFalse(resizing.guestFollows)
    }

    /// Windows asks whether to keep a new resolution, and goes back if not.
    /// The window was fitted to each, so the guest was offered each.
    func testGoingBackToAnEarlierSizeIsNotFollowing() {
        offer(1280, 800, after: 1)
        guest(1920, 1080, after: 2)
        offer(1920, 1080, after: 2)
        guest(1280, 800, after: 5)
        XCTAssertFalse(resizing.guestFollows)
    }

    /// UEFI firmware takes the size on offer when the guest restarts
    func testLateAnswerIsNotFollowing() {
        offer(1500, 900, after: 20)
        guest(1500, 900, after: 60)
        XCTAssertFalse(resizing.guestFollows)
    }

    func testGuestThatStopsFollowing() {
        offer(1500, 900, after: 20)
        guest(1500, 900, after: 21)
        offer(1600, 1000, after: 60)
        guest(1024, 768, after: 100)
        XCTAssertFalse(resizing.guestFollows)
    }

    /// The window waits for a guest that may still be adapting
    func testTimeToSettle() {
        offer(1500, 900, after: 20)
        guest(1024, 768, after: 21)
        XCTAssertEqual(resizing.timeUntilSettled(at: start + 21), 2)
        XCTAssertEqual(resizing.timeUntilSettled(at: start + 24), 0)
        guest(1500, 900, after: 25)
        XCTAssertTrue(resizing.guestFollows)

        // Now that it's known to follow, it gets longer
        offer(1600, 1000, after: 60)
        guest(1024, 768, after: 61)
        XCTAssertEqual(resizing.timeUntilSettled(at: start + 61), 9)
    }

    func testSameWindowSizeAgainIsANewOffer() {
        offer(1500, 900, after: 20)
        guest(1920, 1080, after: 40)
        offer(1920, 1080, after: 40)
        offer(1500, 900, after: 60)
        guest(1500, 900, after: 61)
        XCTAssertTrue(resizing.guestFollows)
    }

    /// The window's first size, before the guest shows anything
    func testSizeOfANewWindowIsNoOffer() {
        resizing = GuestResizing()
        offer(960, 600, after: 0)
        guest(960, 600, after: 2)
        XCTAssertFalse(resizing.guestFollows)
    }
}
#endif
