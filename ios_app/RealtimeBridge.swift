import Foundation
import Combine

/// Bridges BLEManager <-> server transport with low-latency binary frames.
final class RealtimeBridge {
    private let ble: BLEManager
    private let transport: RealtimeTransport
    private var bag = Set<AnyCancellable>()
    private let deviceId = DeviceIdentity.shared

    private var seq: UInt32 = 0
    private let queue = DispatchQueue(label: "rt.bridge.q", qos: .userInteractive)
    private var lastTelemetry = BLEManager.TelemetrySnapshot(powerUpHit: false,
                                                             position: 0,
                                                             batteryPct: 0)
    private var heartbeatTimer: DispatchSourceTimer?
    private let heartbeatInterval: TimeInterval = 1.0

    init(ble: BLEManager, transport: RealtimeTransport) {
        self.ble = ble
        self.transport = transport

        // Receive frames from server
        transport.onInboundData = { [weak self] data in
            self?.handleInbound(data)
        }

        // Observe telemetry and push out frames (subscribe on main actor, then hop to queue)
        Task { @MainActor [weak self] in
            guard let self = self else { return }

            self.ble.telemetryPublisher
                .receive(on: self.queue)
                .sink { [weak self] t in
                    self?.sendTelemetry(t)
                }
                .store(in: &self.bag)
        }
    }

    deinit {
        heartbeatTimer?.cancel()
    }

    func start() {
        transport.connect()
        startHeartbeat()
    }

    func stop()  {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        transport.disconnect()
    }

    // MARK: - Outbound

    private func sendTelemetry(_ t: BLEManager.TelemetrySnapshot) {
        lastTelemetry = t
        seq &+= 1
        let frame = TelemetryFrame(
            seq: seq,
            monotonicMillis: monotonicMillis(),
            powerUpHit: t.powerUpHit,
            batteryPct: t.batteryPct,
            position: t.position
        )
        transport.send(frame.encodeWithDeviceId(deviceId.data))
    }

    /// Periodic heartbeat so the UDP bridge never prunes us for inactivity.
    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + heartbeatInterval,
                   repeating: heartbeatInterval)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.sendTelemetry(self.lastTelemetry)
        }
        t.resume()
        heartbeatTimer = t
    }

    // MARK: - Inbound

    private func handleInbound(_ data: Data) {
        guard let cmd = CommandFrame.decode(data) else { return }

        // BLEManager is @MainActor, so hop there for any calls
        Task { @MainActor [weak self] in
            guard let self = self else { return }

            switch cmd.kind {
            case .left:
                self.ble.pressLeft(cmd.value)
            case .right:
                self.ble.pressRight(cmd.value)
            case .brake:
                self.ble.pressBrake(cmd.value)
            case .power:
                if cmd.value {
                    self.ble.triggerPowerUp()
                }
            case .slowDown:
                if cmd.value {
                    self.ble.triggerSlowDown()
                }
            }
        }
    }
}

/// Persists a stable device identifier so the server can associate packets across reconnects.
final class DeviceIdentity {
    static let shared = DeviceIdentity()

    let string: String
    let data: Data

    private init() {
        let key = "hyperdrive.device.id"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            string = existing
        } else {
            let new = UUID().uuidString.lowercased()
            UserDefaults.standard.set(new, forKey: key)
            string = new
        }
        data = string.data(using: .utf8) ?? Data()
        print("[ID] device id =", string)
    }
}