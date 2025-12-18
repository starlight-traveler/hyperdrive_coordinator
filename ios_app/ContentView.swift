import SwiftUI
import AVKit
import Combine

@MainActor
struct ContentView: View {

    @EnvironmentObject private var ble: BLEManager

    // MARK: Video sources
    enum VideoSource: String, CaseIterable, Identifiable {
        case raceFeed = "Race Feed"
        case rearCam  = "Rear Cam"

        var id: String { rawValue }

        var url: URL {
            switch self {
            case .raceFeed:
                return URL(string: "https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/BigBuckBunny.mp4")!
            case .rearCam:
                return URL(string: "https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/ElephantsDream.mp4")!
            }
        }
    }

    // UI State
    @State private var selectedVideo: VideoSource = .raceFeed
    @State private var player: AVPlayer? = nil

    @State private var hitFlash: Bool = false
    @State private var hitFlashTimer: AnyCancellable?

    // Realtime link
    @State private var roomName: String = "alpha"
    @State private var udpHost: String = "203.0.113.10"
    @State private var udpPort: String = "9000"
    @State private var autoStartLink: Bool = true

    @State private var bridge: RealtimeBridge?
    @State private var transport: RealtimeTransport?

    // Link stats
    @State private var txCount: UInt = 0
    @State private var rxCount: UInt = 0
    @State private var lastRxAt: Date?
    @State private var lastTxAt: Date?
    @State private var linkActive: Bool = false
    @State private var boostCooldown: Int = 0
    @State private var boostCooldownTimer: AnyCancellable?

    @State private var showController: Bool = false

    // Combine
    @State private var cancellables = Set<AnyCancellable>()

    var body: some View {
        NavigationStack {
            Group {
                if showController {
                    controllerScreen
                        .onAppear {
                            print("[UI] showing CONTROLLER SCREEN; ble instance=\(ObjectIdentifier(ble)), isConnected=\(ble.isConnected), peripherals=\(ble.peripherals.count)")
                            player?.play()
                        }
                        .navigationBarBackButtonHidden(true)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                if ble.isConnected {
                                    Menu {
                                        Toggle("Auto start link", isOn: $autoStartLink)
                                        Section("UDP") {
                                            TextField("Room", text: $roomName)
                                                .textInputAutocapitalization(.never)
                                            TextField("Host", text: $udpHost)
                                                .textInputAutocapitalization(.never)
                                                .keyboardType(.URL)
                                            TextField("Port", text: $udpPort)
                                                .keyboardType(.numberPad)
                                        }
                                        Divider()
                                        if linkActive {
                                            Button(role: .destructive) {
                                                stopLink()
                                            } label: { Label("Stop Link", systemImage: "bolt.slash") }
                                        } else {
                                            Button {
                                                startLink()
                                            } label: { Label("Start Link", systemImage: "bolt.horizontal.fill") }
                                        }
                                    } label: {
                                        Label("Link", systemImage: linkActive ? "bolt.horizontal.fill" : "bolt.slash")
                                    }
                                }
                            }
                        }
                } else if ble.peripherals.isEmpty {
                    scanningScreen
                        .onAppear {
                            print("[UI] showing SCANNING screen; ble instance=\(ObjectIdentifier(ble)), isConnected=\(ble.isConnected), peripherals=\(ble.peripherals.count)")
                        }
                } else {
                    deviceList
                        .onAppear {
                            print("[UI] showing DEVICE LIST; ble instance=\(ObjectIdentifier(ble)), isConnected=\(ble.isConnected), peripherals=\(ble.peripherals.count)")
                        }
                }
            }
            .navigationTitle("Hyperdrive")
        }
        // MARK: - Reactive bindings
        .onReceive(ble.$powerUpHit) { v in
            guard v else { return }
            hitFlashTimer?.cancel()
            hitFlash = true
            hitFlashTimer = Timer.publish(every: 0.25, on: .main, in: .common)
                .autoconnect()
                .prefix(1)
                .sink { _ in hitFlash = false }
        }
        .onReceive(ble.$isConnected.removeDuplicates()) { connected in
            print("[UI] onReceive isConnected -> \(connected) (ble instance=\(ObjectIdentifier(ble)))")

            if connected {
                // Switch to controller once we *know* we're connected.
                if !showController {
                    showController = true
                }
                if autoStartLink && !linkActive {
                    startLink()
                }
            } else {
                if showController {
                    print("[UI] isConnected false, hiding controller screen")
                }
                showController = false
                boostCooldown = 0
                boostCooldownTimer?.cancel()
                player?.pause()
                stopLink()
            }
        }
        .onAppear {
            print("[UI] ContentView.onAppear, ble instance=\(ObjectIdentifier(ble)), isConnected=\(ble.isConnected), peripherals=\(ble.peripherals.count)")
            player = AVPlayer(url: selectedVideo.url)

            // Always start with showController = false on appear.
            showController = false

            if !ble.isConnected && ble.peripherals.isEmpty {
                ble.refreshDevices()
            }
        }
        .onChange(of: selectedVideo) { _, newValue in
            player = AVPlayer(url: newValue.url)
            player?.play()
        }
        .onChange(of: showController) { oldValue, newValue in
            print("[UI] showController changed \(oldValue) -> \(newValue)")
            if !newValue && ble.isConnected {
                // If user ever flips this off while still connected, force disconnect.
                ble.disconnect()
            }
        }
    }

    // MARK: Scanning Screen
    private var scanningScreen: some View {
        VStack(spacing: 16) {
            ProgressView("Searching for car…")
            Text(ble.lastLog).font(.footnote).foregroundStyle(.secondary)
            Button("Refresh") { ble.refreshDevices() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Device List
    private var deviceList: some View {
        List(ble.peripherals) { p in
            deviceRow(p)
        }
        .refreshable { ble.refreshDevices() }
    }

    // MARK: Controller Screen
    private var controllerScreen: some View {
        GeometryReader { geo in
            let minSide = min(geo.size.width, geo.size.height)
            let joySize = clamp(value: minSide * 0.20, min: 80, max: 110)
            let pwrSize = clamp(value: minSide * 0.12, min: 54, max: 68)
            let brakeH  = clamp(value: minSide * 0.065, min: 44, max: 56)
            let videoH  = clamp(value: geo.size.height * 0.24, min: 170, max: 220)

            VStack(spacing: 10) {
                // Video header row with compact picker
                HStack {
                    Text("Video").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Picker("Video Source", selection: $selectedVideo) {
                        ForEach(VideoSource.allCases) { src in
                            Text(src.rawValue).tag(src)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelStyle(.titleOnly)
                }
                .padding(.horizontal, 12)

                // Video Player
                Group {
                    if let p = player {
                        VideoPlayer(player: p)
                            .frame(height: videoH)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(hitFlash ? Color.red : Color.clear, lineWidth: 4)
                                    .animation(.easeInOut(duration: 0.25), value: hitFlash)
                            )
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12).fill(Color.gray.opacity(0.15))
                            Text("No video loaded").foregroundStyle(.secondary)
                        }
                        .frame(height: videoH)
                    }
                }
                .padding(.horizontal, 12)

                // Telemetry + Link status row
                VStack(spacing: 6) {
                    HStack(spacing: 16) {
                        Label("Battery \(ble.batteryPct)%", systemImage: "battery.100")
                        Label("Pos \(ble.position)", systemImage: "location.north.line")
                        Label(ble.powerUpHit ? "HIT!" : "—", systemImage: ble.powerUpHit ? "exclamationmark.triangle.fill" : "shield")
                            .foregroundStyle(ble.powerUpHit ? .red : .secondary)
                    }
                    .font(.footnote)

                    HStack(spacing: 14) {
                        Image(systemName: linkActive ? "bolt.horizontal.fill" : "bolt.slash")
                            .foregroundStyle(linkActive ? .green : .secondary)
                        Text("UDP").font(.footnote)
                        Divider().frame(height: 14)
                        Text("TX \(txCount)")
                            .font(.footnote.monospacedDigit())
                        Text("RX \(rxCount)")
                            .font(.footnote.monospacedDigit())
                        if let t = lastRxAt {
                            Text("Last RX \(formatShort(t))").font(.footnote)
                        }
                        Spacer()
                        Button(linkActive ? "Stop Link" : "Start Link") {
                            linkActive ? stopLink() : startLink()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 12)

                // Controls: Joy-Cons (left/right) + center column with powerups + brake
                HStack(alignment: .center, spacing: 10) {

                    // Left Joy-Con
                    PressHoldRoundButton(label: "◀︎", systemSymbol: "arrowtriangle.left.fill") { pressed in
                        ble.pressLeft(pressed)
                        bumpTXIfActive()
                    }
                    .frame(width: joySize, height: joySize)

                    // Center stack: Power-ups + Brake
                    VStack(spacing: 12) {
                        // Power-ups
                        HStack(spacing: 16) {
                            PowerUpCircle(title: boostLabel) {
                                triggerBoost()
                            }
                            .frame(width: pwrSize, height: pwrSize)

                            PowerUpCircle(title: "Slow") {
                                sendSlowDownBroadcast()
                            }
                            .frame(width: pwrSize, height: pwrSize)
                        }
                        // Brake pedal (press & hold)
                        PressHoldCapsuleButton(title: "BRAKE") { pressed in
                            ble.pressBrake(pressed)
                            bumpTXIfActive()
                        }
                        .frame(height: brakeH)
                        .padding(.horizontal, 6)
                    }
                    .frame(maxWidth: .infinity)

                    // Right Joy-Con
                    PressHoldRoundButton(label: "▶︎", systemSymbol: "arrowtriangle.right.fill") { pressed in
                        ble.pressRight(pressed)
                        bumpTXIfActive()
                    }
                    .frame(width: joySize, height: joySize)
                }
                .padding(.horizontal, 8)

                Spacer(minLength: 6)

                // Footer: connection + disconnect
                HStack {
                    Text(ble.isConnected ? "Connected" : "Disconnected")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                    Spacer()
                    Button("Disconnect") {
                        ble.disconnect()
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    // MARK: Device Row
    private func deviceRow(_ peripheral: Peripheral) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(peripheral.name).font(.headline)
                Spacer()
                Button("Connect") { ble.connectPeripheral(peripheral: peripheral) }
                    .buttonStyle(.borderedProminent)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("UUID:\n\(peripheral.id.uuidString)").font(.footnote)
                if let su = peripheral.advertisementServiceUUIDs, !su.isEmpty {
                    Text("Adv Service UUIDs:").font(.footnote.bold())
                    ForEach(su, id: \.self) { Text($0).font(.footnote) }
                }
                HStack(spacing: 8) {
                    Image(systemName: "chart.bar.fill")
                    Text("\(peripheral.rssi) dBm").font(.footnote)
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: Link Control
    private func startLink() {
        stopLink()

        guard let port = UInt16(udpPort) else {
            print("[LINK] Invalid UDP port: \(udpPort)")
            return
        }
        let t = UDPTransport(host: udpHost, port: port, room: roomName, role: .device)
        hookTransport(t)
    }

    private func hookTransport(_ t: RealtimeTransport) {
        // Reset stats
        txCount = 0
        rxCount = 0
        lastRxAt = nil
        lastTxAt = nil

        let b = RealtimeBridge(ble: ble, transport: t)

        // Count outbound telemetry frames
        ble.telemetryPublisher
            .sink { _ in
                DispatchQueue.main.async {
                    self.txCount &+= 1
                    self.lastTxAt = Date()
                }
            }
            .store(in: &cancellables)

        // Count inbound command frames without clobbering bridge's handler.
        let forwardInbound = t.onInboundData
        t.onInboundData = { data in
            forwardInbound?(data)
            DispatchQueue.main.async {
                self.rxCount &+= 1
                self.lastRxAt = Date()
            }
        }

        transport = t
        bridge = b
        b.start()
        linkActive = true
        print("[LINK] Link started (\(type(of: t)))")
    }

    private func stopLink() {
        cancellables.removeAll()
        bridge?.stop()
        transport = nil
        bridge = nil
        linkActive = false
        print("[LINK] Link stopped")
    }

    private func bumpTXIfActive() {
        guard linkActive else { return }
        txCount &+= 1
        lastTxAt = Date()
    }

    // MARK: Helpers
    private func clamp<T: Comparable>(value: T, min: T, max: T) -> T {
        if value < min { return min }
        if value > max { return max }
        return value
    }

    private func formatShort(_ date: Date) -> String {
        let df = DateFormatter()
        df.timeStyle = .medium
        df.dateStyle = .none
        return df.string(from: date)
    }

    private var boostLabel: String {
        boostCooldown > 0 ? "Boost (\(boostCooldown)s)" : "Boost"
    }

    private func triggerBoost() {
        guard boostCooldown == 0 else { return }
        ble.triggerPowerUp()       // local 60s boost
        bumpTXIfActive()

        boostCooldown = 60
        boostCooldownTimer?.cancel()
        boostCooldownTimer = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { _ in
                boostCooldown = max(boostCooldown - 1, 0)
                if boostCooldown == 0 {
                    boostCooldownTimer?.cancel()
                    boostCooldownTimer = nil
                }
            }
    }

    private func sendSlowDownBroadcast() {
        guard let transport else {
            print("[LINK] slow-down ignored (no transport)")
            return
        }
        let idData = DeviceIdentity.shared.data
        let frame = CommandFrame.makeWithDeviceId(kind: .slowDown, value: true, deviceId: idData)
        transport.send(frame)
        DispatchQueue.main.async {
            self.txCount &+= 1
            self.lastTxAt = Date()
        }
    }

}

// MARK: - Reusable Buttons

struct PressHoldRoundButton: View {
    var label: String
    var systemSymbol: String?
    var onChange: (Bool) -> Void

    @GestureState private var isPressed: Bool = false
    @State private var latched: Bool = false

    var body: some View {
        let press = LongPressGesture(minimumDuration: 0)
            .updating($isPressed) { current, state, _ in
                state = current
            }
            .onChanged { _ in
                if !latched { latched = true; onChange(true) }
            }
            .onEnded { _ in
                latched = false
                onChange(false)
            }

        ZStack {
            Circle()
                .fill(Color.blue.opacity(isPressed ? 0.35 : 0.2))
                .overlay(Circle().stroke(Color.blue, lineWidth: 3))
                .shadow(radius: isPressed ? 2 : 6)

            if let s = systemSymbol {
                Image(systemName: s).font(.title)
            } else {
                Text(label).font(.title).bold()
            }
        }
        .contentShape(Circle())
        .gesture(press)
        .animation(.easeInOut(duration: 0.12), value: isPressed)
    }
}

struct PressHoldCapsuleButton: View {
    var title: String
    var onChange: (Bool) -> Void

    @GestureState private var isPressed: Bool = false
    @State private var latched: Bool = false

    var body: some View {
        let press = LongPressGesture(minimumDuration: 0)
            .updating($isPressed) { current, state, _ in
                state = current
            }
            .onChanged { _ in
                if !latched { latched = true; onChange(true) }
            }
            .onEnded { _ in
                latched = false
                onChange(false)
            }

        ZStack {
            Capsule()
                .fill(Color.red.opacity(isPressed ? 0.35 : 0.2))
                .overlay(Capsule().stroke(Color.red, lineWidth: 3))
                .shadow(radius: isPressed ? 2 : 6)
            Text(title).font(.headline).bold()
        }
        .contentShape(Capsule())
        .gesture(press)
        .animation(.easeInOut(duration: 0.12), value: isPressed)
    }
}

struct PowerUpCircle: View {
    var title: String
    var onTap: () -> Void

    @State private var tapFlash = false

    var body: some View {
        Button {
            tapFlash = true
            onTap()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { tapFlash = false }
        } label: {
            ZStack {
                Circle()
                    .fill(tapFlash ? Color.green.opacity(0.35) : Color.green.opacity(0.2))
                    .overlay(Circle().stroke(Color.green, lineWidth: 3))
                Text(title).font(.subheadline).bold()
            }
            .animation(.easeInOut(duration: 0.12), value: tapFlash)
        }
        .buttonStyle(.plain)
    }
}
