#if os(macOS)
import XCTest
@testable import VMCtlKit

/// The clipboard of a guest with SPICE's agent, which another SpiceAgent plays:
/// both sides speak the same.
final class SpiceAgentTests: XCTestCase {
    private var toGuest = Data(), toMac = Data()
    private lazy var mac = SpiceAgent { [unowned self] in toGuest += $0 }
    private lazy var guest = SpiceAgent { [unowned self] in toMac += $0 }

    /// Pass on what was sent until nobody has more to say, in odd pieces.
    @discardableResult
    private func talk() -> (atMac: [SpiceAgent.Event], atGuest: [SpiceAgent.Event]) {
        var events: (atMac: [SpiceAgent.Event], atGuest: [SpiceAgent.Event]) = ([], [])
        while !toGuest.isEmpty || !toMac.isEmpty {
            let forGuest = Data(toGuest.prefix(777)), forMac = Data(toMac.prefix(777))
            toGuest = Data(toGuest.dropFirst(777))
            toMac = Data(toMac.dropFirst(777))
            events.atGuest += guest.receive(forGuest)
            events.atMac += mac.receive(forMac)
        }
        return events
    }

    private func connect() {
        mac.connectionChanged(isOpen: true)
        guest.connectionChanged(isOpen: true)
        guest.share(true, hasText: false)
        talk()
    }

    /// The guest wants the text as soon as it hears of it, as this one always does.
    func testCopyOnTheMac() {
        connect()
        mac.share(true, hasText: true)
        XCTAssertEqual(talk().atMac, [.wantsText])
        let text = String(repeating: "Grüße\n", count: 5000)
        mac.send(text: text)
        XCTAssertEqual(talk().atGuest, [.copied(text)])
    }

    func testCopyInTheGuest() {
        connect()
        mac.share(true, hasText: false)
        guest.share(true, hasText: true)
        XCTAssertEqual(talk().atGuest, [.wantsText])
        guest.send(text: "a\r\nb")
        XCTAssertEqual(talk().atMac, [.copied("a\nb")])
    }

    /// The window is in the background
    func testNothingPassesWhileNotShared() {
        connect()
        mac.share(false, hasText: true)
        guest.share(true, hasText: true)
        let events = talk()
        XCTAssertEqual(events.atMac, [])
        XCTAssertEqual(events.atGuest, [])
        mac.send(text: "secret")
        XCTAssertEqual(talk().atGuest, [])
    }

    /// The window goes to the background between the offer and the request
    func testOfferIsTakenBack() {
        connect()
        mac.share(true, hasText: true)
        mac.share(false, hasText: false)
        XCTAssertEqual(talk().atMac, [])
        mac.send(text: "secret")
        XCTAssertEqual(talk().atGuest, [])
    }

    /// The agent starts after the window is in front
    func testOfferBeforeTheAgentIsThere() {
        mac.share(true, hasText: true)
        connect()
        XCTAssertEqual(toGuest.count + toMac.count, 0)
        mac.send(text: "early")
        XCTAssertEqual(talk().atGuest, [.copied("early")])
    }

    func testNonsense() {
        connect()
        XCTAssertEqual(mac.receive(Data(repeating: 0xff, count: 100)), [])
        mac.share(true, hasText: false)
        guest.share(true, hasText: true)
        XCTAssertEqual(talk().atGuest, [.wantsText], "it goes on afterwards")
    }
}
#endif
