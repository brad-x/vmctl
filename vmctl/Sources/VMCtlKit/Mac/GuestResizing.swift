import CoreGraphics
import Foundation

/// Finds out whether a guest adapts its screen to vmctl's window.
///
/// When the window's size changes, the guest is offered a screen of that size.
/// Linux desktops take it; Windows and classic Mac OS don't, and nothing tells
/// us so. What does is the size the guest changes to next: the one it was just
/// offered, or one that somebody chose in the guest.
public struct GuestResizing {
    /// How long a guest may take to adapt. QEMU itself waits a second before
    /// it passes a new size on. A guest that restarts may take the offered size
    /// as well, for its firmware, but later than this.
    static let timeToAnswer: TimeInterval = 10
    /// How long to wait for a guest to settle after an offer: it may show
    /// another size on its way to the one it was offered.
    static let timeToSettle: TimeInterval = 3
    /// Some guests only have widths that are a multiple of 8
    static let tolerance: CGFloat = 8

    /// Whether the guest took a size that it was offered last
    public private(set) var guestFollows = false

    /// Whether it ever took one
    private var hasFollowed = false
    private var guestSize = CGSize.zero
    private var lastOffer = CGSize.zero
    private var offers: [(size: CGSize, time: Date)] = []

    public init() {}

    /// The guest is offered a screen of the window's size.
    public mutating func offered(_ size: CGSize, at time: Date = Date()) {
        guard size != lastOffer else { return }
        lastOffer = size
        // Nothing to learn when there's no guest yet, or it has this size
        // already because the window was fitted to it
        guard guestSize != .zero, !Self.isSame(size, guestSize) else { return }
        guestFollows = false
        offers.removeAll { time.timeIntervalSince($0.time) > Self.timeToAnswer }
        offers.append((size, time))
    }

    /// The guest's screen has a new size.
    public mutating func guestChanged(to size: CGSize, at time: Date = Date()) {
        guestSize = size
        // Any recent offer: the window may have changed again since
        let isAnswer = offers.contains {
            Self.isSame(size, $0.size) && time.timeIntervalSince($0.time) <= Self.timeToAnswer
        }
        // Once it follows, it still does when it shows something else for a
        // while, such as a text screen during a restart
        if isAnswer {
            guestFollows = true
            hasFollowed = true
        }
    }

    /// How long to wait before a size that the guest wasn't offered is taken
    /// for its own choice; 0 if it is one. A guest that has followed before
    /// gets all the time there is.
    public func timeUntilSettled(at time: Date = Date()) -> TimeInterval {
        guard !guestFollows, let offer = offers.last else { return 0 }
        let patience = hasFollowed ? Self.timeToAnswer : Self.timeToSettle
        return max(0, patience - time.timeIntervalSince(offer.time))
    }

    private static func isSame(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
    }
}
