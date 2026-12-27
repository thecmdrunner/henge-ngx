import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    let model: LinuxModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(OmarchyResources.memoryKey) private var memoryGB = OmarchyResources.defaultMemoryGB
    @AppStorage(OmarchyResources.cpuKey) private var cpus = OmarchyResources.defaultCPUs
    @AppStorage(JITCoordinator.autoEnableKey) private var startsItself = LoopbackVPN.isBuiltIn
    @AppStorage(OmarchyResources.retinaKey) private var sharp = true
    @AppStorage(OmarchyResources.touchKey) private var touchScreen = true
    @AppStorage(OmarchyResources.batteryKey) private var optimizeBattery = false
    @AppStorage(OmarchyResources.soundKey) private var sound = true
    @AppStorage(OmarchyClipboardSync.enabledKey) private var clipboard = true
    @AppStorage(HardwareMouse.speedKey) private var pointerSpeed = 1.0
    @AppStorage(HardwareMouse.scrollSpeedKey) private var scrollSpeed = 0.3
    @AppStorage(HardwareMouse.reverseKey) private var reverseScrolling = false
    @AppStorage(LinuxModel.developerKey) private var developer = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Start when Rove opens", isOn: $startsItself)
                    Stepper(value: $memoryGB, in: OmarchyResources.memoryChoices) { amount("Memory", "\(memoryGB) GB") }
                    Stepper(value: $cpus, in: OmarchyResources.cpuChoices) { amount("Processors", "\(cpus)") }
                    Toggle("Sound", isOn: $sound)
                } header: { Text("Linux") } footer: {
                    Text(memoryGB > Device.suggestedRAMGB
                         ? "More than \(Device.suggestedRAMGB) GB is a lot for this \(Device.name), which may close Rove when Linux gets busy."
                         : "Memory, processors and sound change the next time Linux starts.")
                        .foregroundStyle(memoryGB > Device.suggestedRAMGB ? Theme.danger : Theme.muted)
                }
                .listRowBackground(Theme.raised)
                Section {
                    Picker("Your fingers", selection: $touchScreen) {
                        Text("Touch the screen").tag(true)
                        Text("Move the pointer").tag(false)
                    }
                    if Device.isPad { Toggle("Sharpest picture", isOn: $sharp) }
                    Toggle("Share copied text", isOn: $clipboard)
                    NavigationLink("Mouse and trackpad") { pointer }
                } header: { Text("Using it") } footer: {
                    Text("Tap with four fingers for the keyboard and the power button. Files in the Files app under Rove › Shared are in Linux too. If the \(Device.name) keeps asking about pasting, set Paste from Other Apps to Allow in Settings › Apps › Rove.")
                        .foregroundStyle(Theme.muted)
                }
                .listRowBackground(Theme.raised)
                Section {
                    Toggle("Optimize battery", isOn: $optimizeBattery)
                } header: { Text("Battery") } footer: {
                    Text("Motion in Linux stays at 60 frames a second, so it takes less power and looks a little less smooth. Low Power Mode on the \(Device.name) does the same.")
                        .foregroundStyle(Theme.muted)
                }
                .listRowBackground(Theme.raised)
                Section {
                    Toggle("Developer mode", isOn: $developer)
                    if developer { NavigationLink("Under the hood") { DeveloperSettings(model: model, close: { dismiss() }) } }
                } footer: {
                    Text("Shows how Rove works underneath. You don’t need it to use Linux.")
                        .foregroundStyle(Theme.muted)
                }
                .listRowBackground(Theme.raised)
                Section {
                    LabeledContent("Version", value: Self.version)
                    Link("Source code and licences", destination: URL(string: "https://github.com/thecmdrunner/rove")!)
                } footer: {
                    Text("Rove is free software under the GPL. It is built on henge-ngx, Henge, Husk and StikJIT.")
                        .foregroundStyle(Theme.muted)
                }
                .listRowBackground(Theme.raised)
            }
            .rovePage("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.font(Theme.font(17, 650)) }
            }
        }
        .tint(Theme.accent)
        .tallSheet()
        .presentationBackground(Theme.surface)
        .presentationCornerRadius(28)
        .onAppear {
            let safe = OmarchyResources(memoryGB: memoryGB, cpus: cpus)
            if safe.memoryGB != memoryGB { memoryGB = safe.memoryGB }
            if safe.cpus != cpus { cpus = safe.cpus }
        }
    }

    private var pointer: some View {
        Form {
            Section {
                VStack(alignment: .leading) { Text("Pointer speed"); Slider(value: $pointerSpeed, in: 0.5...3) }
                VStack(alignment: .leading) { Text("Scroll speed"); Slider(value: $scrollSpeed, in: 0.1...1.5) }
                Toggle("Reverse scrolling", isOn: $reverseScrolling)
            } footer: { Text("Pointer speed changes the next time Linux starts.") }
            .listRowBackground(Theme.raised)
        }
        .rovePage("Mouse and trackpad")
    }

    private func amount(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(Theme.muted)
        }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
}

/// Developer mode. The names here are the real ones, on purpose.
private struct DeveloperSettings: View {
    let model: LinuxModel
    let close: () -> Void
    @ObservedObject private var jit = JITCoordinator.shared
    @State private var settingUp = false
    @State private var picking = false
    @State private var problem: String?
    @AppStorage(OmarchyResources.pointerKey) private var capturePointer = false
    @AppStorage(PhysicalMouseButtons.swapKey) private var swapMouseButtons = false
    @AppStorage(EngineTuning.fastFlushKey) private var fastFlush = true
    @AppStorage(EngineTuning.wfiSpinKey) private var wfiSpin = false
    @AppStorage(EngineTuning.superblocksKey) private var superblocks = true
    @AppStorage(EngineTuning.hotLoopsKey) private var hotLoops = EngineTuning.defaultHotLoops
    @AppStorage(EngineTuning.groupsKey) private var groups = true
    @AppStorage(JITBootstrap.codeCacheKey) private var codeCacheMB = JITBootstrap.defaultCodeCacheMB

    var body: some View {
        Form {
            Section {
                LabeledContent("Status", value: JITBootstrap.ready ? "On" : "Off")
                LabeledContent("Pairing", value: jit.hasPairing ? "Paired" : "Not paired")
                Picker("Method", selection: $jit.method) { ForEach(JITMethod.allCases) { Text($0.title).tag($0) } }
                Button("Set up JIT") { settingUp = true }
                Toggle("Reconnect Tailscale after JIT", isOn: $jit.restoreTailscaleAfterJIT)
                if jit.restoreTailscaleAfterJIT {
                    Link("Create the shortcut", destination: URL(string: "shortcuts://create-shortcut")!)
                }
            } header: { Text("JIT") } footer: {
                Text(jit.restoreTailscaleAfterJIT
                     ? "In Shortcuts, name it “\(TailscaleRestore.shortcutName)” and give it Tailscale’s Connect action. Rove runs it when Tailscale was on before."
                     : jit.method == .automatic ? jit.automaticDescription : "Rove uses \(jit.method.title).")
            }
            .listRowBackground(Theme.raised)
            Section {
                Picker("Code cache", selection: $codeCacheMB) {
                    Text("512 MB").tag(512)
                    Text("1 GB").tag(1024)
                    Text("1.5 GB").tag(1536)
                }
                Toggle("Superblocks", isOn: $superblocks)
                Toggle("Hot loops", isOn: $hotLoops)
                Toggle("Grouped memory accesses", isOn: $groups)
                Toggle("Quicker wake from idle", isOn: $wfiSpin)
                Toggle("Faster disk writes", isOn: $fastFlush)
            } header: { Text("Engine") } footer: {
                Text("The code cache changes when you close and reopen Rove, the rest when Linux starts. Faster disk writes can lose the last few if the \(Device.name) loses power.")
            }
            .listRowBackground(Theme.raised)
            Section {
                Toggle("Capture the pointer in full screen", isOn: $capturePointer)
                Toggle("Swap right and middle buttons", isOn: $swapMouseButtons)
            } header: { Text("Mouse") } footer: {
                Text("Capturing suits games. The pointer then moves without the \(Device.name)’s speed and acceleration.")
            }
            .listRowBackground(Theme.raised)
            Section {
                LabeledContent("Increased limit", value: Entitlements.increasedMemory ? "On" : "Off")
                LabeledContent("Limit at launch", value: ByteText.string(UInt64(Entitlements.memoryLimitAtLaunch)))
                LabeledContent("Free now", value: ByteText.string(UInt64(henge_available_memory())))
            } header: { Text("Memory") }
            .listRowBackground(Theme.raised)
            Section {
                ShareLink(item: HengeLog.logFileURL) { Text("Share the log") }
                if case .notInstalled = model.state { Button("Install from a ZIP…") { picking = true } }
            }
            .listRowBackground(Theme.raised)
        }
        .rovePage("Under the hood")
        .sheet(isPresented: $settingUp) { JITSetupFlow() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url): close(); model.install(from: .file(url))
            case .failure(let error): problem = error.localizedDescription
            }
        }
        .alert("Couldn’t open the file", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
    }
}

private extension View {
    /// Room for the whole list on an iPad.
    @ViewBuilder func tallSheet() -> some View {
        if #available(iOS 18.0, *), Device.isPad {
            presentationSizing(.form).frame(minHeight: min(820, UIScreen.main.bounds.height - 120))
        } else {
            self
        }
    }

    func rovePage(_ title: String) -> some View {
        font(Theme.font(17))
            .foregroundStyle(Theme.text)
            .scrollContentBackground(.hidden)
            .background(Theme.surface)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
