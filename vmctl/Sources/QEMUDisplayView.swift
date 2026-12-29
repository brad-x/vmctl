import AppKit
import IOSurface

/// Shows the screen of a QEMU VM, and sends it the keyboard and the mouse.
@MainActor
final class QEMUDisplayView: NSView, QEMUDisplayConnectionDelegate {
    /// See QEMUConfig.usesRetina
    var retina = true { didSet { if retina != oldValue { reportSize() } } }
    /// The guest's screen has a new size, in pixels
    var onGuestResized: ((CGSize) -> Void)?
    var onDisconnected: (() -> Void)?
    /// Whether the guest has the mouse, and only Control-Option-G frees it
    var onCaptureChanged: ((Bool) -> Void)?
    /// Whether the guest takes positions (a tablet) or movements (a mouse)
    var onMouseModeChanged: ((_ takesPositions: Bool) -> Void)?

    private(set) var guestSize = CGSize.zero
    private var resizing = GuestResizing()
    /// Whether the guest adapts to the window's size
    var guestFollows: Bool { resizing.guestFollows }
    /// See GuestResizing
    var timeUntilGuestSettled: TimeInterval { resizing.timeUntilSettled() }
    private var connection: QEMUDisplayConnection? { didSet { clipboard.connection = connection } }
    let clipboard = SharedClipboard(isOn: true)

    private let picture = CALayer()
    private let pointerLayer = CALayer()
    private var pointer: QEMUPointer?
    private var pointerPosition = CGPoint.zero
    private var pointerVisible = false
    private var cursor = QEMUDisplayView.noCursor

    private var takesPositions = true
    /// Only for guests that take movements
    private var isCaptured = false { didSet { if isCaptured != oldValue { captureChanged() } } }
    private var pointerInside = false
    private var heldButtons: Set<QEMUDisplayConnection.Button> = []
    private var scrolled = CGPoint.zero
    private var keyUpMonitor: Any?

    private static let noCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = .black
        picture.isOpaque = true
        picture.contentsGravity = .resize
        pointerLayer.isHidden = true
        layer?.addSublayer(picture)
        picture.addSublayer(pointerLayer)
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func connect(to socket: String) throws {
        connection = try QEMUDisplayConnection(to: socket, delegate: self)
        reportSize()
    }

    /// Leave the VM, which runs on.
    func disconnect() {
        isCaptured = false
        connection?.close()
        connection = nil
    }

    // MARK: Picture

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private func withoutAnimation(_ change: () -> Void, completion: (() -> Void)? = nil) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)
        change()
        CATransaction.commit()
    }

    func display(shows surface: IOSurface, shown: @escaping @Sendable () -> Void) {
        let size = CGSize(width: surface.width, height: surface.height)
        withoutAnimation({
            picture.contents = surface
            if size != guestSize {
                guestSize = size
                resizing.guestChanged(to: size)
                onGuestResized?(size)
                layoutPicture()
            }
        }, completion: shown)
    }

    func displayDisconnected() {
        guard connection != nil else { return }     // we left
        isCaptured = false
        connection = nil
        onDisconnected?()
    }

    /// As large as fits, in the guest's proportions
    private func layoutPicture() {
        guard guestSize.width > 0, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / guestSize.width, bounds.height / guestSize.height)
        let size = CGSize(width: guestSize.width * scale, height: guestSize.height * scale)
        picture.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(),
                               y: ((bounds.height - size.height) / 2).rounded(),
                               width: size.width, height: size.height)
        // Whole screen pixels for each of the guest's are sharpest without smoothing
        let pixels = scale * (window?.backingScaleFactor ?? 1)
        let isExact = pixels > 0.999 && abs(pixels - pixels.rounded()) < 0.001
        picture.magnificationFilter = isExact ? .nearest : .linear
        picture.minificationFilter = isExact ? .nearest : .linear
        updatePointer()
    }

    override func layout() {
        super.layout()
        withoutAnimation({ layoutPicture() })
        if !inLiveResize { reportSize() }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        reportSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        withoutAnimation({ layoutPicture() })
        reportSize()
    }

    /// Offer the guest a screen of the window's size.
    private func reportSize() {
        guard let connection, let screen = window?.screen, bounds.width > 0 else { return }
        let scale = retina ? window?.backingScaleFactor ?? 1 : 1
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let physical = number.map { CGDisplayScreenSize($0.uint32Value) } ?? .zero
        let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        resizing.offered(pixels)
        connection.windowChanged(
            pixels: pixels,
            millimetres: CGSize(width: bounds.width / screen.frame.width * physical.width,
                                height: bounds.height / screen.frame.height * physical.height),
            refreshRate: Double(screen.maximumFramesPerSecond))
    }

    /// What the window shows, in the guest's own size
    func screenshot() throws -> CGImage {
        guard let image = (picture.contents as? IOSurface)?.picture() else { throw VMCtlError.configError("the VM hasn't shown anything yet")
        }
        return image
    }

    // MARK: Pointer
    //
    // With positions, the Mac's own pointer takes the shape of the guest's, so
    // it never lags. With movements, the guest's is drawn where the guest says.

    func display(pointer: QEMUPointer) {
        self.pointer = pointer
        updatePointer()
    }

    func display(pointerAt point: CGPoint, visible: Bool) {
        pointerPosition = point
        let changed = visible != pointerVisible
        pointerVisible = visible
        if changed || !takesPositions { updatePointer() }
    }

    func displayWantsClipboard() { clipboard.guestWantsText() }
    func display(copied text: String) { clipboard.guestCopied(text) }

    func display(takesPositions: Bool) {
        self.takesPositions = takesPositions
        if takesPositions { isCaptured = false }
        updatePointer()
        onMouseModeChanged?(takesPositions)
    }

    private func image(of pointer: QEMUPointer) -> CGImage? {
        guard let data = CGDataProvider(data: pointer.pixels as CFData) else { return nil }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.first.rawValue
        return CGImage(width: pointer.width, height: pointer.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: pointer.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: info), provider: data, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    private func updatePointer() {
        cursor = Self.noCursor
        var layerImage: CGImage?
        if pointerVisible, let pointer, let image = image(of: pointer), guestSize.width > 0 {
            let scale = picture.frame.width / guestSize.width
            let size = NSSize(width: CGFloat(pointer.width) * scale, height: CGFloat(pointer.height) * scale)
            let hot = NSPoint(x: CGFloat(pointer.hotX) * scale, y: CGFloat(pointer.hotY) * scale)
            if takesPositions, size.width >= 1 {
                cursor = NSCursor(image: NSImage(cgImage: image, size: size), hotSpot: hot)
            } else {
                layerImage = image
                withoutAnimation({
                    pointerLayer.frame = CGRect(x: pointerPosition.x * scale, y: pointerPosition.y * scale,
                                                width: size.width, height: size.height)
                })
            }
        }
        withoutAnimation({
            pointerLayer.contents = layerImage
            pointerLayer.isHidden = layerImage == nil
        })
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        guard connection != nil, takesPositions else { return }
        addCursorRect(picture.frame.intersection(bounds), cursor: cursor)
    }

    // MARK: Mouse

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited,
                                                              .inVisibleRect], owner: self))
    }

    /// Give the mouse to a guest that takes movements.
    func captureMouse() {
        guard connection != nil, !takesPositions else { return }
        isCaptured = true
    }

    /// Hide the pointer and send every movement to the guest, or stop that.
    private func captureChanged() {
        CGAssociateMouseAndMouseCursorPosition(isCaptured ? 0 : 1)
        if isCaptured { NSCursor.hide() } else { NSCursor.unhide() }
        onCaptureChanged?(isCaptured)
    }

    private func moved(_ event: NSEvent) {
        if takesPositions {
            guard guestSize.width > 0, picture.frame.width > 0 else { return }
            let point = convert(event.locationInWindow, from: nil)
            let scale = guestSize.width / picture.frame.width
            connection?.move(to: CGPoint(x: (point.x - picture.frame.minX) * scale,
                                         y: (point.y - picture.frame.minY) * scale), in: guestSize)
        } else if isCaptured, event.deltaX != 0 || event.deltaY != 0 {
            connection?.move(byX: Int(event.deltaX), y: Int(event.deltaY))
        }
    }

    private func button(_ button: QEMUDisplayConnection.Button, down: Bool, _ event: NSEvent) {
        if down, !takesPositions, !isCaptured {
            isCaptured = true               // this click was for us
            return
        }
        // A press outside isn't the guest's, but a release always is
        if down { heldButtons.insert(button) } else if heldButtons.remove(button) == nil { return }
        moved(event)
        connection?.button(button, down: down)
    }

    private func otherButton(_ event: NSEvent) -> QEMUDisplayConnection.Button {
        switch event.buttonNumber {
        case 3: return .side
        case 4: return .extra
        default: return .middle
        }
    }

    override func mouseEntered(with event: NSEvent) { pointerInside = true }
    override func mouseExited(with event: NSEvent) { pointerInside = false }
    override func mouseMoved(with event: NSEvent) { moved(event) }
    override func mouseDragged(with event: NSEvent) { moved(event) }
    override func rightMouseDragged(with event: NSEvent) { moved(event) }
    override func otherMouseDragged(with event: NSEvent) { moved(event) }
    override func mouseDown(with event: NSEvent) { button(.left, down: true, event) }
    override func mouseUp(with event: NSEvent) { button(.left, down: false, event) }
    override func rightMouseDown(with event: NSEvent) { button(.right, down: true, event) }
    override func rightMouseUp(with event: NSEvent) { button(.right, down: false, event) }
    override func otherMouseDown(with event: NSEvent) { button(otherButton(event), down: true, event) }
    override func otherMouseUp(with event: NSEvent) { button(otherButton(event), down: false, event) }

    override func scrollWheel(with event: NSEvent) {
        // Trackpads send many small steps in points, mice whole lines
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 12 : 1
        scrolled.x += event.scrollingDeltaX / step
        scrolled.y += event.scrollingDeltaY / step
        turnWheel(&scrolled.y, up: .wheelUp, down: .wheelDown)
        turnWheel(&scrolled.x, up: .wheelLeft, down: .wheelRight)
    }

    private func turnWheel(_ amount: inout CGFloat, up: QEMUDisplayConnection.Button,
                           down: QEMUDisplayConnection.Button) {
        while abs(amount) >= 1 {
            let button = amount > 0 ? up : down
            connection?.button(button, down: true)
            connection?.button(button, down: false)
            amount -= amount > 0 ? 1 : -1
        }
    }

    // MARK: Keyboard

    /// Press keys that macOS would keep, and release them again.
    func press(_ combination: KeyCombination) async {
        let keys = combination.keys.compactMap(QEMUKeys.linuxCode)
        keys.forEach { connection?.key($0, down: true) }
        try? await Task.sleep(for: KeyCombination.duration)
        keys.reversed().forEach { connection?.key($0, down: false) }
    }

    /// Command keys are the guest's while it has the pointer.
    private var takesCommandKeys: Bool { isCaptured || (takesPositions && pointerInside) }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains([.control, .option]), event.charactersIgnoringModifiers?.lowercased() == "g" {
            isCaptured = false
            connection?.releaseKeys()
            return
        }
        // The guest repeats keys by itself
        guard !event.isARepeat, let key = QEMUKeys.linuxCode(for: event.keyCode) else { return }
        connection?.key(key, down: true)
    }

    override func keyUp(with event: NSEvent) {
        if let key = QEMUKeys.linuxCode(for: event.keyCode) { connection?.key(key, down: false) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, window?.isKeyWindow == true,
              event.modifierFlags.contains(.command), takesCommandKeys else { return false }
        keyDown(with: event)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        guard let connection else { return }
        if event.keyCode == 0x39 {
            // macOS only tells when the lock changes
            connection.key(QEMUKeys.capsLock, down: true)
            connection.key(QEMUKeys.capsLock, down: false)
        } else if let (key, down) = QEMUKeys.modifier(in: event) {
            if down, event.keyCode == 0x37 || event.keyCode == 0x36, !takesCommandKeys { return }
            connection.key(key, down: down)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyUpMonitor.map(NSEvent.removeMonitor)
        keyUpMonitor = nil
        guard window != nil else { return }
        // AppKit keeps the release of a key to itself while Command is down
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            if let self, event.window === self.window, event.modifierFlags.contains(.command),
               self.window?.firstResponder === self {
                self.keyUp(with: event)
                return nil
            }
            return event
        }
        reportSize()
    }

    /// The window lost the keyboard: we won't hear of keys that go up now.
    func lostFocus() {
        isCaptured = false
        connection?.releaseKeys()
        heldButtons.forEach { connection?.button($0, down: false) }
        heldButtons = []
    }
}
