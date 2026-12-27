import SwiftUI
import Metal
import QuartzCore

/// Linux's screen, with Rove's few controls floating over it.
struct OmarchyConsole: View {
    let session: OmarchySession
    let active: Bool
    /// The start screen or Settings is on top.
    let covered: Bool
    let desktopAppeared: () -> Void
    let openSettings: () -> Void
    @State private var typing = false
    @State private var confirmingPower = false
    @State private var confirmingForce = false
    @State private var clipboard = false
    @State private var hidden = true
    @State private var anchor: UnitPoint?
    @State private var manual = false
    @State private var showHint = false
    @AppStorage(OmarchyResources.hintsKey) private var hintsShown = 0
    @AppStorage(OmarchyResources.pointerKey) private var capturePointer = false
    @AppStorage(OmarchyResources.touchKey) private var touchScreen = true
    @AppStorage(OmarchyResources.retinaKey) private var retina = true
    @AppStorage(OmarchyClipboardSync.enabledKey) private var syncClipboard = true
    @AppStorage(LinuxModel.developerKey) private var developer = false

    private var canHide: Bool { !session.resumeFailed && session.phase != .stopping }
    private var pointerEnabled: Bool {
        active && session.phase == .running && !session.resumeFailed &&
            !confirmingPower && !confirmingForce && !clipboard && !covered
    }

    var body: some View {
        ZStack {
            if session.resumeFailed {
                ContentUnavailableView {
                    Label("Linux is paused", systemImage: "pause.circle")
                } description: {
                    Text("It didn’t wake up. What was open is still there.")
                } actions: {
                    Button("Try Again") { session.retryResume() }
                }
            } else {
                OmarchyScreen(retina: retina, active: active && session.phase != .paused,
                           checkControls: checkControls,
                           pointerEnabled: pointerEnabled, capture: capturePointer && hidden && !typing,
                           touchScreen: touchScreen,
                           desktopAppeared: desktopAppeared, reveal: { setHidden(false) })
                    // Touch desktops open their panels from the screen's edges. iPadOS answers a second swipe.
                    .defersSystemGestures(on: touchScreen ? .all : [])
                    .overlay { KeyboardCatcher(active: $typing).frame(width: 0, height: 0) }
                    .accessibilityAction(named: "Show controls") { setHidden(false) }
                    .ignoresSafeArea(.container)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if covered {
                EmptyView()
            } else if !hidden || !canHide {
                OmarchyFloatingControls(anchor: $anchor) { buttons }
                    .transition(.opacity)
            } else if showHint {
                Text("Tap with four fingers for the keyboard and power")
                    .font(Theme.font(16, 550))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .glass(in: Capsule())
                    .padding(.horizontal).padding(.top, 52)
                    .allowsHitTesting(false)
                    .task {
                        do { try await Task.sleep(for: .seconds(5)) } catch { return }
                        withAnimation { showHint = false }
                    }
            }
        }
        .onChange(of: active) { _, value in
            if !value { clipboard = false }
        }
        .onChange(of: covered) { _, covered in
            if covered { typing = false } else if hidden { hint() }
        }
        // Off while the clipboard control is open: the guest takes one transfer at a time.
        // Not before the desktop shows, either: iPadOS may ask to allow the paste, and that stops the app until answered.
        .task(id: syncClipboard && !Autopilot.unattended && active && session.phase == .running && !session.resumeFailed && !clipboard && !covered) {
            guard syncClipboard, !Autopilot.unattended, active, session.phase == .running, !session.resumeFailed, !clipboard, !covered else { return }
            while !Task.isCancelled {
                await OmarchyClipboardSync.device.step(guest: UInt64(henge_vm_generation()))
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .alert("Turn Linux off now?", isPresented: $confirmingForce) {
            Button("Turn Off Now", role: .destructive) { session.forceStop() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Unsaved work will be lost, and files being written may be damaged.")
        }
    }

    // Reuse the screen's existing checks. An explicit choice while Linux
    // starts takes precedence over auto-hiding when its panel appears.
    private func checkControls() {
        guard session.phase == .running else { return }
        switch henge_vm_arch_controls(hidden ? 1 : 0) {
        case 1: setHidden(false)
        case 2: setHidden(true)
        case 3 where !manual && !typing && !clipboard && !confirmingPower && !confirmingForce:
            setHidden(true, automatic: true)
        default: break
        }
    }

    private func setHidden(_ value: Bool, automatic: Bool = false) {
        guard !value || canHide else { return }
        if !automatic { manual = true }
        guard value != hidden else { return }
        if value {
            typing = false
            clipboard = false
            hint()
        } else {
            showHint = false
        }
        withAnimation(.easeInOut(duration: 0.2)) { hidden = value }
    }

    private func hint() {
        showHint = hintsShown < 5
        if showHint { hintsShown += 1 }
    }

    @ViewBuilder private var buttons: some View {
        if session.phase == .stopping {
            ProgressView().controlSize(.small)
            Text("Shutting down…").font(Theme.font(15)).lineLimit(1)
        } else if !session.resumeFailed {
            control("Hide controls", icon: "eye.slash") { setHidden(true) }
            control("Keyboard", icon: "keyboard") { typing.toggle() }
                .foregroundStyle(typing ? Theme.accent : Theme.text)
            if developer {
                control("Copied text", icon: "doc.on.clipboard") { clipboard = true }
                    .disabled(session.phase != .running)
                    .popover(isPresented: $clipboard) {
                        OmarchyClipboard()
                            .presentationCompactAdaptation(.popover)
                    }
            }
            control("Settings", icon: "gearshape", action: openSettings)
            Divider().frame(height: 22).padding(.horizontal, 4)
        }
        control("Power", icon: "power") { confirmingPower = true }
            .confirmationDialog("Linux", isPresented: $confirmingPower, titleVisibility: .visible) {
                if !session.resumeFailed {
                    Button("Shut Down") { session.shutDown() }
                }
                Button("Turn Off Now…", role: .destructive) { confirmingForce = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Save your work first.")
            }
    }

    private func control(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }
}

private struct OmarchyFloatingControls<Content: View>: View {
    @Binding var anchor: UnitPoint?
    @ViewBuilder let content: () -> Content
    @State private var width: CGFloat = 0
    @GestureState private var drag: CGSize = .zero

    var body: some View {
        GeometryReader { proxy in
            let dx = max(0, proxy.size.width - width - 16)
            let dy = max(0, proxy.size.height - 66)
            let x = dx * (anchor?.x ?? 0.5)
            let y = anchor.map { dy * $0.y } ?? min(42, dy)
            HStack(spacing: 0) {
                Image(systemName: "line.3.horizontal")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 38, height: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Move controls")
                    .gesture(DragGesture(coordinateSpace: .global)
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { value in
                            anchor = UnitPoint(x: min(1, max(0, (x + value.translation.width) / max(1, dx))),
                                               y: min(1, max(0, (y + value.translation.height) / max(1, dy))))
                        })
                content()
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 19, weight: .medium))
            .buttonStyle(.plain)
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(height: 50)
            .glass(in: Capsule())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .position(x: (proxy.size.width - dx) / 2 + min(dx, max(0, x + drag.width)),
                      y: 33 + min(dy, max(0, y + drag.height)))
        }
    }
}

/// One transfer with Linux's clipboard: 1 done, 0 no answer, or the helper's error. Give text to send it, nil to fetch.
@MainActor private func exchangeClipboard(_ text: String?) async -> (result: Int32, text: String?) {
    let ticket = henge_vm_arch_clipboard_begin(text)
    guard ticket != 0 else { return (OmarchyClipboard.notReady, nil) }
    defer { henge_vm_arch_clipboard_cancel(ticket) }
    for _ in 0..<125 where !Task.isCancelled {
        var response: UnsafeMutablePointer<CChar>?
        let result = henge_vm_arch_clipboard_result(ticket, &response)
        if result == 0 {
            try? await Task.sleep(for: .milliseconds(40))
            continue
        }
        defer { free(response) }
        return (result, response.flatMap { String(validatingUTF8: $0) })
    }
    return (0, nil)
}

private extension OmarchyClipboardSync {
    static let device = OmarchyClipboardSync(
        board: .init(changeCount: { UIPasteboard.general.changeCount },
                     read: {
                         let board = UIPasteboard.general
                         guard board.hasStrings || board.hasURLs else { return nil }
                         return board.string ?? board.url?.absoluteString
                     },
                     write: { UIPasteboard.general.string = $0 }),
        exchange: { text in
            let reply = await exchangeClipboard(text)
            if reply.result == 1 { return .done(reply.text) }
            return reply.result == -2 && text == nil ? .done(nil) : .unavailable
        })
}

/// A transfer on request, and the switch for automatic sync.
/// Sending text changes the Wayland selection without typing or pressing Return.
private struct OmarchyClipboard: View {
    static let notReady: Int32 = -100
    @State private var transfer: Task<Void, Never>?
    @State private var message: String?
    @AppStorage(OmarchyClipboardSync.enabledKey) private var sync = true
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Copied text").font(.headline)
            Toggle("Share automatically", isOn: $sync)
            HStack(spacing: 12) {
                PasteButton(payloadType: String.self) { values in
                    if let text = values.first { begin(text) }
                }
                Button("Copy from Linux") { begin(nil) }
                    .buttonStyle(.bordered)
            }
            .disabled(transfer != nil)
            .labelStyle(.titleAndIcon)
            if transfer != nil {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Text(message ?? "Paste sends text to Linux.").font(.footnote).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.body)
        .foregroundStyle(.primary)
        .tint(.accentColor)
        .frame(idealWidth: 270)
        .padding(18)
        .onDisappear { transfer?.cancel() }
    }

    private func begin(_ text: String?) {
        guard scenePhase == .active, transfer == nil else { return }
        if let text, !OmarchyClipboardSync.canSend(text) {
            message = "Choose plain text up to 1 MiB."
            return
        }
        transfer = Task { @MainActor in
            defer { transfer = nil }
            let reply = await exchangeClipboard(text)
            guard !Task.isCancelled else { return }
            switch reply.result {
            case 1 where text != nil:
                message = "Ready in Linux. Press Ctrl‑V, or Ctrl‑Shift‑V in Terminal."
            case 1 where reply.text != nil:
                UIPasteboard.general.string = reply.text
                message = "Copied from Linux. You can paste in another app."
            case 0: message = "Linux didn’t respond. Try again."
            case -2: message = "Copy some text in Linux first."
            case -3: message = "Choose plain text up to 1 MiB."
            case Self.notReady: message = "Wait for the desktop, then try again."
            default: message = "Couldn’t transfer text. Try again with the desktop open."
            }
        }
    }
}

/// wlroots sends the changed regions of each window straight to the host
/// compositor. No display link, pixel readback or per-frame SwiftUI updates.
private struct ArchMetalScreen: UIViewRepresentable {
    let retina: Bool

    final class Screen: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        private var attached = false
        private var requested: ArchDisplayLayout?
        private var resize: Task<Void, Never>?
        var retina = false {
            didSet { if oldValue != retina { setNeedsLayout() } }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { detach() } else { setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let screen = window?.windowScene?.screen, bounds.width > 0, bounds.height > 0,
                  let target = layer as? CAMetalLayer else { return }
            if contentScaleFactor != screen.nativeScale { contentScaleFactor = screen.nativeScale }
            if let layout = ArchDisplayLayout(view: bounds.size, screen: screen.bounds.size,
                                              native: screen.nativeBounds.size, retina: retina,
                                              isPad: Device.isPad), requested != layout {
                requested = layout
                resize?.cancel()
                let generation = henge_vm_generation()
                resize = Task {
                    // Coalesce intermediate rotation, keyboard and window sizes.
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                    guard generation == henge_vm_generation() else { return }
                    henge_vm_arch_resize(layout.width, layout.height, layout.scale)
                }
            }
            // The Metal presenter owns drawableSize across mode changes.
            guard !attached else { return }
            guard let device = MTLCreateSystemDefaultDevice() else { return }
            target.device = device
            target.pixelFormat = .bgra8Unorm
            target.framebufferOnly = false
            target.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            target.isOpaque = true
            attached = true
            henge_vm_set_arch_layer(Unmanaged.passUnretained(target).toOpaque())
        }

        func detach() {
            resize?.cancel()
            resize = nil
            requested = nil
            guard attached else { return }
            henge_vm_set_arch_layer(nil)
            attached = false
        }
    }

    func makeUIView(context: Context) -> Screen { Screen() }
    func updateUIView(_ uiView: Screen, context: Context) { uiView.retina = retina }
    static func dismantleUIView(_ uiView: Screen, coordinator: ()) { uiView.detach() }
}

/// Boot console and fallback for software Wayland. Keep the prior immutable
/// XRGB8888 copy alive for comparison and only publish changed frames.
private actor ArchFrameSource {
    private var storage: CGDataProvider?
    private var previous: UnsafePointer<UInt8>?
    private var count = 0

    func next() -> CGImage? {
        var pixels: UnsafePointer<UInt8>?
        var width: Int32 = 0, height: Int32 = 0, stride: Int32 = 0
        let result = withExtendedLifetime(storage) {
            henge_vm_arch_frame(previous, count, &pixels, &width, &height, &stride)
        }
        guard result == 0, let pixels else { return nil }
        let bytes = Int(stride) * Int(height)
        guard let provider = CGDataProvider(dataInfo: nil, data: pixels, size: bytes, releaseData: { _, data, _ in
            henge_vm_free_display(data.assumingMemoryBound(to: UInt8.self))
        }) else {
            henge_vm_free_display(pixels)
            return nil
        }
        let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue).union(.byteOrder32Little)
        guard let frame = CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: Int(stride), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format,
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        storage = provider
        previous = pixels
        count = bytes
        return frame
    }
}

private struct OmarchyScreen: View {
    let retina: Bool
    let active: Bool
    let checkControls: () -> Void
    let pointerEnabled: Bool
    let capture: Bool
    let touchScreen: Bool
    let desktopAppeared: () -> Void
    let reveal: () -> Void
    @State private var size: CGSize = .zero
    @State private var image: CGImage?
    @State private var metal = false

    private struct Focus: Equatable {
        let enabled: Bool
        let capture: Bool
        let size: CGSize
    }

    var body: some View {
        let focus = Focus(enabled: pointerEnabled, capture: capture, size: size)
        ZStack {
            Color.black
            // Set the viewport during boot so the first Wayland frame and
            // newly launched applications already have the right density.
            if active {
                ArchMetalScreen(retina: retina)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(metal ? 1 : 0)
                    .allowsHitTesting(false)
            }
            if !metal || !active {
                if let image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.medium).scaledToFit()
                } else {
                    ProgressView()
                }
            }
        }
        .accessibilityLabel("Linux desktop")
        .overlay { ArchTrackpad(metal: metal, retina: retina, touchScreen: touchScreen, reveal: reveal) }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .task(id: focus) {
            // Return the system pointer for Rove's own controls. Ask again
            // once the window settles after multitasking or a foreground return.
            HardwareMouse.shared.focusArch(active: focus.enabled, capture: focus.capture)
            guard focus.enabled && focus.capture else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            HardwareMouse.shared.focusArch(active: true, capture: true)
        }
        .task(id: metal) {
            // The first frames are black. Wait for the wallpaper, but not for
            // ever: someone may have chosen a black one.
            guard metal else { return }
            let limit = ContinuousClock.now + .seconds(8)
            while henge_vm_arch_painted() == 0, .now < limit {
                guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
            }
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            desktopAppeared()
        }
        .task {
            // No desktop in all this time: show what Linux has to say instead.
            guard (try? await Task.sleep(for: .seconds(120))) != nil else { return }
            desktopAppeared()
        }
        .task(id: active) {
            guard active else { return }
            var frames = ArchFrameSource()
            var idle = 0
            while !Task.isCancelled {
                checkControls()
                if henge_vm_arch_metal() != 0 {
                    if !metal {
                        metal = true
                        image = nil
                        frames = ArchFrameSource()
                    }
                    // Only watch for returning to the Linux text console.
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    continue
                }
                if metal { metal = false }
                let serial = henge_vm_input_serial()
                if let frame = await frames.next() {
                    guard !Task.isCancelled else { return }
                    image = frame
                    idle = 0
                } else {
                    idle += 1
                }
                // During idle periods check for input cheaply between frames.
                for _ in 0..<(idle > 12 ? 4 : 1) {
                    do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
                    if henge_vm_input_serial() != serial { break }
                }
            }
        }
    }
}
