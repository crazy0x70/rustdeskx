import Cocoa
import AVFoundation
import FlutterMacOS
import desktop_multi_window
// import bitsdojo_window_macos

import desktop_drop
import device_info_plus
import flutter_custom_cursor
import package_info_plus
import path_provider_foundation
import screen_retriever
import sqflite
// import tray_manager
import uni_links_desktop
import url_launcher_macos
import wakelock_plus
import window_manager
import window_size
import texture_rgba_renderer

// Global state for relative mouse mode
// All properties and methods must be accessed on the main thread since they
// interact with NSEvent monitors, CoreGraphics APIs, and Flutter channels.
// Note: We avoid @MainActor to maintain macOS 10.14 compatibility.
class RelativeMouseState {
    static let shared = RelativeMouseState()

    var enabled = false
    var eventMonitor: Any?
    var deltaChannel: FlutterMethodChannel?
    var accumulatedDeltaX: CGFloat = 0
    var accumulatedDeltaY: CGFloat = 0

    private init() {}
}

// Hosts FlutterViewController above a full-window behind-window
// NSVisualEffectView and a dedicated floating Liquid Glass sidebar view
// (NSGlassEffectView on macOS 26+, continuous-corner .sidebar NSVisualEffectView
// on macOS 12.3–15) for the main window only (remote session subwindows keep
// their default opaque FlutterViewController).
private final class VibrancyContainerViewController: NSViewController {
    let flutterViewController: FlutterViewController
    let visualEffectView: NSVisualEffectView
    let sidebarGlassView: NSView
    private let initialFrame: NSRect

    init(flutterViewController: FlutterViewController, initialFrame: NSRect) {
        self.flutterViewController = flutterViewController
        self.initialFrame = NSRect(origin: .zero, size: initialFrame.size)
        self.visualEffectView = NSVisualEffectView(frame: self.initialFrame)
        self.sidebarGlassView = Self.makeSidebarGlassView(
            frame: Self.sidebarGlassFrame(for: self.initialFrame)
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeSidebarGlassView(frame: NSRect) -> NSView {
        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: frame)
            glassView.style = .regular
            glassView.cornerRadius = 20
            glassView.tintColor = nil
            return glassView
        } else {
            let fallback = NSVisualEffectView(frame: frame)
            fallback.material = .sidebar
            fallback.blendingMode = .behindWindow
            fallback.state = .active
            fallback.wantsLayer = true
            fallback.layer?.cornerRadius = 20
            fallback.layer?.cornerCurve = .continuous
            fallback.layer?.masksToBounds = true
            return fallback
        }
    }

    private static func sidebarGlassFrame(for bounds: NSRect) -> NSRect {
        if bounds.width <= 320 {
            let inset = bounds.insetBy(dx: 8, dy: 8)
            return NSRect(
                x: inset.origin.x,
                y: inset.origin.y,
                width: max(0, inset.width),
                height: max(0, inset.height)
            )
        }
        return NSRect(
            x: 10,
            y: 10,
            width: 268,
            height: max(0, bounds.height - 20)
        )
    }

    private func applyFallbackCornerMaskIfNeeded() {
        if #available(macOS 26.0, *) {
            return
        }
        sidebarGlassView.wantsLayer = true
        sidebarGlassView.layer?.cornerRadius = 20
        sidebarGlassView.layer?.cornerCurve = .continuous
        sidebarGlassView.layer?.masksToBounds = true
    }

    override func loadView() {
        visualEffectView.material = .underWindowBackground
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .active
        visualEffectView.autoresizingMask = [.width, .height]
        self.view = visualEffectView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        sidebarGlassView.frame = Self.sidebarGlassFrame(for: visualEffectView.bounds)
        visualEffectView.addSubview(sidebarGlassView)
        applyFallbackCornerMaskIfNeeded()

        addChild(flutterViewController)
        let flutterView = flutterViewController.view
        flutterView.frame = visualEffectView.bounds
        flutterView.autoresizingMask = [.width, .height]
        visualEffectView.addSubview(
            flutterView,
            positioned: .above,
            relativeTo: sidebarGlassView
        )
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        (view.window as? MainFlutterWindow)?.layoutTrafficLightsIfNeeded()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let bounds = visualEffectView.bounds
        sidebarGlassView.frame = Self.sidebarGlassFrame(for: bounds)
        applyFallbackCornerMaskIfNeeded()
        flutterViewController.view.frame = bounds
        (view.window as? MainFlutterWindow)?.layoutTrafficLightsIfNeeded()
    }
}

class MainFlutterWindow: NSWindow {
    private static let fullscreenWorkAreaSizes = NSMapTable<NSWindow, NSValue>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private static let fullscreenObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.willEnterFullScreenNotification,
        object: nil,
        queue: .main
    ) { notification in
        guard let window = notification.object as? NSWindow,
              let screen = window.screen else {
            return
        }
        fullscreenWorkAreaSizes.setObject(
            NSValue(size: screen.visibleFrame.size),
            forKey: window
        )
    }

    private var trafficLightObservers: [NSObjectProtocol] = []
    private var isPositioningTrafficLights = false

    deinit {
        for observer in trafficLightObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installTrafficLightObservers() {
        guard trafficLightObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let observedNames: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didBecomeKeyNotification,
        ]
        for name in observedNames {
            let observer = center.addObserver(
                forName: name,
                object: self,
                queue: .main
            ) { [weak self] notification in
                guard let self = self else { return }
                self.layoutTrafficLightsIfNeeded()
                if notification.name == NSWindow.didExitFullScreenNotification {
                    DispatchQueue.main.async { [weak self] in
                        self?.layoutTrafficLightsIfNeeded()
                    }
                }
            }
            trafficLightObservers.append(observer)
        }
    }

    func layoutTrafficLightsIfNeeded() {
        guard !isPositioningTrafficLights else { return }
        guard !styleMask.contains(.fullScreen), frame.width > 320 else { return }

        isPositioningTrafficLights = true
        defer { isPositioningTrafficLights = false }

        let buttonSpecs: [(NSWindow.ButtonType, CGFloat)] = [
            (.closeButton, 22.0),
            (.miniaturizeButton, 42.0),
            (.zoomButton, 62.0),
        ]
        let centerFromTop: CGFloat = 18.0

        for (buttonType, targetX) in buttonSpecs {
            guard let button = standardWindowButton(buttonType),
                  let superview = button.superview else {
                continue
            }
            let buttonHeight = button.frame.height
            let maxY = max(0.0, superview.bounds.height - buttonHeight)
            let desiredY: CGFloat
            if superview.isFlipped {
                desiredY = centerFromTop - buttonHeight / 2.0
            } else {
                desiredY = superview.bounds.height - centerFromTop - buttonHeight / 2.0
            }
            let clampedY = min(max(0.0, desiredY), maxY)
            let targetOrigin = NSPoint(x: targetX, y: floor(clampedY))
            if abs(button.frame.origin.x - targetOrigin.x) > 0.5 ||
                abs(button.frame.origin.y - targetOrigin.y) > 0.5 {
                button.setFrameOrigin(targetOrigin)
            }
        }
    }

    override func layoutIfNeeded() {
        super.layoutIfNeeded()
        layoutTrafficLightsIfNeeded()
    }

    override func awakeFromNib() {
        rustdesk_core_main();
        _ = MainFlutterWindow.fullscreenObserver
        let flutterViewController = FlutterViewController.init()
        self.isOpaque = false
        self.backgroundColor = NSColor.clear
        flutterViewController.backgroundColor = NSColor.clear

        let windowFrame = self.frame
        let vibrancyViewController = VibrancyContainerViewController(
            flutterViewController: flutterViewController,
            initialFrame: self.contentLayoutRect
        )
        self.contentViewController = vibrancyViewController
        self.setFrame(windowFrame, display: true)
        self.installTrafficLightObservers()
        self.layoutTrafficLightsIfNeeded()
        self.makeFirstResponder(flutterViewController.view)
        // register self method handler
        let registrar = flutterViewController.registrar(forPlugin: "RustDeskPlugin")
        setMethodHandler(registrar: registrar)

        RegisterGeneratedPlugins(registry: flutterViewController)

        FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
            // Register the plugin which you want access from other isolate.
            // DesktopLifecyclePlugin.register(with: controller.registrar(forPlugin: "DesktopLifecyclePlugin"))
            // Note: copy below from above RegisterGeneratedPlugins
            self.setMethodHandler(registrar: controller.registrar(forPlugin: "RustDeskPlugin"))
            DesktopDropPlugin.register(with: controller.registrar(forPlugin: "DesktopDropPlugin"))
            DeviceInfoPlusMacosPlugin.register(with: controller.registrar(forPlugin: "DeviceInfoPlusMacosPlugin"))
            FlutterCustomCursorPlugin.register(with: controller.registrar(forPlugin: "FlutterCustomCursorPlugin"))
            FPPPackageInfoPlusPlugin.register(with: controller.registrar(forPlugin: "FPPPackageInfoPlusPlugin"))
            PathProviderPlugin.register(with: controller.registrar(forPlugin: "PathProviderPlugin"))
            SqflitePlugin.register(with: controller.registrar(forPlugin: "SqflitePlugin"))
            // TrayManagerPlugin.register(with: controller.registrar(forPlugin: "TrayManagerPlugin"))
            UniLinksDesktopPlugin.register(with: controller.registrar(forPlugin: "UniLinksDesktopPlugin"))
            UrlLauncherPlugin.register(with: controller.registrar(forPlugin: "UrlLauncherPlugin"))
            WakelockPlusMacosPlugin.register(with: controller.registrar(forPlugin: "WakelockPlusMacosPlugin"))
            WindowSizePlugin.register(with: controller.registrar(forPlugin: "WindowSizePlugin"))
            TextureRgbaRendererPlugin.register(with: controller.registrar(forPlugin: "TextureRgbaRendererPlugin"))
        }

        super.awakeFromNib()
    }

    override public func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        super.order(place, relativeTo: otherWin)
        hiddenWindowAtLaunch()
    }

    /// Override window theme.
    public func setWindowInterfaceMode(window: NSWindow, themeName: String) {
        window.appearance = NSAppearance(named: themeName == "light" ? .aqua : .darkAqua)
    }

    private func enableNativeRelativeMouseMode(channel: FlutterMethodChannel) -> Bool {
        assert(Thread.isMainThread, "enableNativeRelativeMouseMode must be called on the main thread")
        let state = RelativeMouseState.shared
        if state.enabled {
            // Already enabled: update the channel so this caller receives deltas.
            state.deltaChannel = channel
            return true
        }

        // Dissociate mouse from cursor position - this locks the cursor in place
        // Do this FIRST before setting any state
        let result = CGAssociateMouseAndMouseCursorPosition(0)
        if result != CGError.success {
            NSLog("[RustDesk] Failed to dissociate mouse from cursor position: %d", result.rawValue)
            return false
        }

        // Only set state after CG call succeeds
        state.deltaChannel = channel
        state.accumulatedDeltaX = 0
        state.accumulatedDeltaY = 0

        // Add local event monitor to capture mouse delta.
        // Note: Local event monitors are always called on the main thread,
        // so accessing main-thread-only state is safe here.
        state.eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak state] event in
            guard let state = state else { return event }
            // Guard against race: mode may be disabled between weak capture and this check.
            guard state.enabled else { return event }
            let deltaX = event.deltaX
            let deltaY = event.deltaY

            if deltaX != 0 || deltaY != 0 {
                // Accumulate delta (main thread only - NSEvent local monitors always run on main thread)
                state.accumulatedDeltaX += deltaX
                state.accumulatedDeltaY += deltaY

                // Only send if we have integer movement
                let intX = Int(state.accumulatedDeltaX)
                let intY = Int(state.accumulatedDeltaY)

                if intX != 0 || intY != 0 {
                    state.accumulatedDeltaX -= CGFloat(intX)
                    state.accumulatedDeltaY -= CGFloat(intY)

                    // Send delta to Flutter (already on main thread)
                    state.deltaChannel?.invokeMethod("onMouseDelta", arguments: ["dx": intX, "dy": intY])
                }
            }

            return event
        }

        // Check if monitor was created successfully
        if state.eventMonitor == nil {
            NSLog("[RustDesk] Failed to create event monitor for relative mouse mode")
            // Re-associate mouse since we failed
            CGAssociateMouseAndMouseCursorPosition(1)
            state.deltaChannel = nil
            return false
        }

        // Set enabled LAST after everything succeeds
        state.enabled = true
        return true
    }

    private func disableNativeRelativeMouseMode() {
        assert(Thread.isMainThread, "disableNativeRelativeMouseMode must be called on the main thread")
        let state = RelativeMouseState.shared
        if !state.enabled { return }

        state.enabled = false

        // Remove event monitor
        if let monitor = state.eventMonitor {
            NSEvent.removeMonitor(monitor)
            state.eventMonitor = nil
        }

        state.deltaChannel = nil
        state.accumulatedDeltaX = 0
        state.accumulatedDeltaY = 0

        // Re-associate mouse with cursor position (non-blocking with async retry)
        let result = CGAssociateMouseAndMouseCursorPosition(1)
        if result != CGError.success {
            NSLog("[RustDesk] Failed to re-associate mouse with cursor position: %d, scheduling retry...", result.rawValue)
            // Non-blocking retry after 50ms
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                let retryResult = CGAssociateMouseAndMouseCursorPosition(1)
                if retryResult != CGError.success {
                    NSLog("[RustDesk] Retry failed to re-associate mouse: %d. Cursor may remain locked.", retryResult.rawValue)
                }
            }
        }
    }

    public func setMethodHandler(registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "org.rustdesk.rustdesk/host", binaryMessenger: registrar.messenger)
        channel.setMethodCallHandler({
            (call, result) -> Void in
                switch call.method {
                case "setWindowTheme":
                    let arg = call.arguments as! [String: Any]
                    let themeName = arg["themeName"] as? String
                    guard let window = registrar.view?.window else {
                        result(nil)
                        return
                    }
                    self.setWindowInterfaceMode(window: window,themeName: themeName ?? "light")
                    result(nil)
                    break;
                case "terminate":
                    NSApplication.shared.terminate(self)
                    result(nil)
                case "canRecordAudio":
                    switch AVCaptureDevice.authorizationStatus(for: .audio) {
                    case .authorized:
                        result(1)
                        break
                    case .notDetermined:
                        result(0)
                        break
                    default:
                        result(-1)
                        break
                    }
                case "requestRecordAudio":
                    AVCaptureDevice.requestAccess(for: .audio, completionHandler: { granted in
                        DispatchQueue.main.async {
                            result(granted)
                        }
                    })
                    break
                case "bumpMouse":
                    var dx = 0
                    var dy = 0

                    if let argMap = call.arguments as? [String: Any] {
                        dx = (argMap["dx"] as? Int) ?? 0
                        dy = (argMap["dy"] as? Int) ?? 0
                    }
                    else if let argList = call.arguments as? [Any] {
                        dx = argList.count >= 1 ? (argList[0] as? Int) ?? 0 : 0
                        dy = argList.count >= 2 ? (argList[1] as? Int) ?? 0 : 0
                    }

                    var mouseLoc: CGPoint

                    if let dummyEvent = CGEvent(source: nil) { // can this ever fail?
                        mouseLoc = dummyEvent.location
                    }
                    else if let screenFrame = NSScreen.screens.first?.frame {
                        // NeXTStep: Origin is lower-left of primary screen, positive is up
                        // Cocoa Core Graphics: Origin is upper-left of primary screen, positive is down
                        let nsMouseLoc = NSEvent.mouseLocation

                        mouseLoc = CGPoint(
                            x: nsMouseLoc.x,
                            y: NSHeight(screenFrame) - nsMouseLoc.y)
                    }
                    else {
                        result(false)
                        break
                    }

                    let newLoc = CGPoint(x: mouseLoc.x + CGFloat(dx), y: mouseLoc.y + CGFloat(dy))

                    CGDisplayMoveCursorToPoint(0, newLoc)

                    // By default, Cocoa suppresses mouse events briefly after a call to warp the
                    // cursor to a new location. This is good if you want to draw the user's
                    // attention to the fact that the mouse is now in a particular location, but
                    // it's bad in this case; we get called as part of the handling of edge
                    // scrolling, which means the mouse is typically still in motion, and we want
                    // the cursor to keep moving smoothly uninterrupted.
                    //
                    // This function's main action is to toggle whether the mouse cursor is
                    // associated with the mouse position, but setting it to true when it's
                    // already true has the side-effect of cancelling this motion suppression.
                    //
                    // However, we must NOT call this when relative mouse mode is active,
                    // as it would break the pointer lock established by enableNativeRelativeMouseMode.
                    if !RelativeMouseState.shared.enabled {
                        CGAssociateMouseAndMouseCursorPosition(1 /* true */)
                    }

                    result(true)

                case "enableNativeRelativeMouseMode":
                    let success = self.enableNativeRelativeMouseMode(channel: channel)
                    result(success)

                case "disableNativeRelativeMouseMode":
                    self.disableNativeRelativeMouseMode()
                    result(true)

                case "getMacOSWorkAreaSize":
                    guard Thread.isMainThread,
                          let window = registrar.view?.window,
                          let size = MainFlutterWindow.fullscreenWorkAreaSizes
                            .object(forKey: window)?.sizeValue else {
                        result(nil)
                        break
                    }
                    result([Double(size.width), Double(size.height)])

                default:
                    result(FlutterMethodNotImplemented)
                }
        })
    }
}
