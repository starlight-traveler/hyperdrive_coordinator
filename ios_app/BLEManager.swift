import Foundation
import CoreBluetooth
import Combine

struct Peripheral: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let advertisementServiceUUIDs: [String]?
    let peripheral: CBPeripheral

    static func == (lhs: Peripheral, rhs: Peripheral) -> Bool { lhs.id == rhs.id }
}

@MainActor
final class BLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    enum ESP32Constants {
        static let serviceUUID            = "4fafc201-1fb5-459e-8fcc-c5c9c331914b"
        static let charGoRightUUID        = "11111111-1111-1111-1111-111111111101"
        static let charGoLeftUUID         = "11111111-1111-1111-1111-111111111102"
        static let charPowerUpActUUID     = "11111111-1111-1111-1111-111111111103"
        static let charBrakeUUID          = "11111111-1111-1111-1111-111111111104"
        static let charSlowDownUUID       = "11111111-1111-1111-1111-111111111105"
        static let charPowerUpHitUUID     = "22222222-2222-2222-2222-222222222201"
        static let charPositionUUID       = "22222222-2222-2222-2222-222222222202"
        static let charBatteryUUID        = "22222222-2222-2222-2222-222222222203"
    }

    // CoreBluetooth
    private var central: CBCentralManager!
    private var connected: CBPeripheral?
    private var lastTarget: Peripheral?
    private var reconnectAttempts: Int = 0
    private let maxReconnectAttempts: Int = 3
    private var userInitiatedDisconnect = false

    // Characteristics
    private var chGoRight: CBCharacteristic?
    private var chGoLeft: CBCharacteristic?
    private var chPowerUpAct: CBCharacteristic?
    private var chBrake: CBCharacteristic?
    private var chSlowDown: CBCharacteristic?
    private var chPowerUpHit: CBCharacteristic?
    private var chPosition: CBCharacteristic?
    private var chBattery: CBCharacteristic?

    // Published UI state
    @Published var peripherals: [Peripheral] = [] {
        didSet {
            print("[BLE] peripherals changed, count=\(peripherals.count)")
        }
    }

    @Published var isConnected: Bool = false {
        didSet {
            print("[BLE] isConnected changed -> \(isConnected) (instance=\(ObjectIdentifier(self)))")
        }
    }

    @Published var powerUpHit: Bool = false
    @Published var position: Int16 = 0
    @Published var batteryPct: UInt8 = 0
    @Published var lastLog: String = "" {
        didSet { print("[BLE LOG]", lastLog) }
    }

    // Telemetry publisher
    struct TelemetrySnapshot {
        let powerUpHit: Bool
        let position: Int16
        let batteryPct: UInt8
    }

    private let telemSubject = PassthroughSubject<TelemetrySnapshot, Never>()
    var telemetryPublisher: AnyPublisher<TelemetrySnapshot, Never> {
        telemSubject.eraseToAnyPublisher()
    }

    override init() {
        super.init()
        print("BLEManager.init ->", ObjectIdentifier(self))

        // Callbacks on main queue == main actor
        central = CBCentralManager(delegate: self, queue: .main)
        log("Manager ready")
    }

    // MARK: - Public controls

    func pressLeft(_ pressed: Bool)  {
        print("[BLE] pressLeft(\(pressed))")
        writeBool(pressed, to: chGoLeft)
    }

    func pressRight(_ pressed: Bool) {
        print("[BLE] pressRight(\(pressed))")
        writeBool(pressed, to: chGoRight)
    }

    func pressBrake(_ pressed: Bool) {
        print("[BLE] pressBrake(\(pressed))")
        writeBool(pressed, to: chBrake)
    }

    func triggerPowerUp() {
        print("[BLE] triggerPowerUp()")
        guard let ch = chPowerUpAct, let p = connected else {
            print("[BLE] triggerPowerUp aborted (no char or peripheral)")
            return
        }
        p.writeValue(Data([1]), for: ch, type: .withResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let p2 = self.connected, let ch2 = self.chPowerUpAct else { return }
            p2.writeValue(Data([0]), for: ch2, type: .withResponse)
        }
    }

    func triggerSlowDown() {
        print("[BLE] triggerSlowDown()")
        guard let ch = chSlowDown, let p = connected else {
            print("[BLE] triggerSlowDown aborted (no char or peripheral)")
            return
        }
        p.writeValue(Data([1]), for: ch, type: .withResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let p2 = self.connected, let ch2 = self.chSlowDown else { return }
            p2.writeValue(Data([0]), for: ch2, type: .withResponse)
        }
    }

    // MARK: - Scan / Connect

    func refreshDevices() {
        print("[BLE] refreshDevices(), central.state=\(central.state.rawValue)")
        guard central.state == .poweredOn else {
            log("Bluetooth not powered on")
            return
        }
        peripherals.removeAll()
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        log("Scanning…")
    }

    func connectPeripheral(peripheral: Peripheral) {
        print("[BLE] connectPeripheral \(peripheral.name) (\(peripheral.id)) on instance \(ObjectIdentifier(self))")

        guard central.state == .poweredOn else {
            log("Bluetooth not powered on")
            return
        }

        userInitiatedDisconnect = false
        reconnectAttempts = 0
        lastTarget = peripheral
        connected = peripheral.peripheral
        guard let target = connected else {
            log("Peripheral unavailable")
            return
        }
        target.delegate = self

        if target.state == .connected {
            log("Already connected to \(peripheral.name). Preparing controls…")
            finishConnection(with: target)
            return
        }

        central.stopScan()
        central.connect(target, options: nil)
        log("Connecting to \(peripheral.name)…")
    }

    func disconnect() {
        print("[BLE] disconnect()")
        userInitiatedDisconnect = true
        reconnectAttempts = 0
        if let p = connected {
            central.cancelPeripheralConnection(p)
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        print("[BLE] centralManagerDidUpdateState state=\(central.state.rawValue) instance=\(ObjectIdentifier(self))")
        switch central.state {
        case .poweredOn:
            refreshDevices()
        case .unauthorized:
            log("Bluetooth unauthorized")
        case .unsupported:
            log("Bluetooth unsupported")
        case .poweredOff:
            log("Bluetooth is off")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber) {

        let name = peripheral.name ?? "Unknown"
        print("[BLE] didDiscover \(name), rssi=\(RSSI) instance=\(ObjectIdentifier(self))")

        guard name.contains("Hyperdrive_Car") || name.contains("ESP32") else { return }

        let ads = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?
            .map { $0.uuidString }

        let p = Peripheral(id: peripheral.identifier,
                           name: name,
                           rssi: RSSI.intValue,
                           advertisementServiceUUIDs: ads,
                           peripheral: peripheral)

        if !peripherals.contains(p) {
            peripherals.append(p)
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didConnect peripheral: CBPeripheral) {
        print("[BLE] didConnect \(peripheral.identifier) on instance \(ObjectIdentifier(self))")
        finishConnection(with: peripheral)
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        print("[BLE] didFailToConnect \(peripheral.identifier) err=\(String(describing: error)) instance=\(ObjectIdentifier(self))")
        log("Failed to connect: \(error?.localizedDescription ?? "Unknown")")
        isConnected = false
        connected = nil
        if !userInitiatedDisconnect {
            scheduleReconnect()
            return
        }
        refreshDevices()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        print("[BLE] didDisconnect \(peripheral.identifier) err=\(String(describing: error)) instance=\(ObjectIdentifier(self))")
        log("Disconnected")
        isConnected = false
        connected = nil
        chGoRight = nil
        chGoLeft = nil
        chPowerUpAct = nil
        chBrake = nil
        chSlowDown = nil
        chPowerUpHit = nil
        chPosition = nil
        chBattery = nil
        powerUpHit = false
        position = 0
        batteryPct = 0
        peripherals.removeAll()

        if userInitiatedDisconnect {
            userInitiatedDisconnect = false
            reconnectAttempts = 0
            refreshDevices()
        } else {
            scheduleReconnect()
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverServices error: Error?) {
        print("[BLE] didDiscoverServices, err=\(String(describing: error)) instance=\(ObjectIdentifier(self))")
        if let e = error {
            log("discoverServices error: \(e.localizedDescription)")
            return
        }
        peripheral.services?.forEach { svc in
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        print("[BLE] didDiscoverCharacteristicsFor service=\(service.uuid) err=\(String(describing: error)) instance=\(ObjectIdentifier(self))")
        if let e = error {
            log("discoverCharacteristics error: \(e.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }

        for c in chars {
            switch c.uuid.uuidString.lowercased() {
            case ESP32Constants.charGoRightUUID.lowercased():
                chGoRight = c
            case ESP32Constants.charGoLeftUUID.lowercased():
                chGoLeft = c
            case ESP32Constants.charPowerUpActUUID.lowercased():
                chPowerUpAct = c
            case ESP32Constants.charBrakeUUID.lowercased():
                chBrake = c
            case ESP32Constants.charSlowDownUUID.lowercased():
                chSlowDown = c
            case ESP32Constants.charPowerUpHitUUID.lowercased():
                chPowerUpHit = c
                peripheral.setNotifyValue(true, for: c)
            case ESP32Constants.charPositionUUID.lowercased():
                chPosition = c
                peripheral.setNotifyValue(true, for: c)
            case ESP32Constants.charBatteryUUID.lowercased():
                chBattery = c
                peripheral.setNotifyValue(true, for: c)
            default:
                break
            }
        }

        if let c = chPowerUpHit  { peripheral.readValue(for: c) }
        if let c = chPosition    { peripheral.readValue(for: c) }
        if let c = chBattery     { peripheral.readValue(for: c) }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let e = error {
            log("updateValue error: \(e.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }

        switch characteristic.uuid.uuidString.lowercased() {
        case ESP32Constants.charPowerUpHitUUID.lowercased():
            powerUpHit = (data.first ?? 0) != 0
        case ESP32Constants.charPositionUUID.lowercased():
            if data.count >= 2 {
                position = data.withUnsafeBytes { $0.load(as: Int16.self) }
            }
        case ESP32Constants.charBatteryUUID.lowercased():
            if let b = data.first { batteryPct = b }
        default:
            break
        }

        telemSubject.send(
            .init(powerUpHit: powerUpHit,
                  position: position,
                  batteryPct: batteryPct)
        )
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let e = error {
            log("write error: \(e.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func finishConnection(with peripheral: CBPeripheral) {
        connected = peripheral
        connected?.delegate = self

        chGoRight = nil
        chGoLeft = nil
        chPowerUpAct = nil
        chBrake = nil
        chSlowDown = nil
        chPowerUpHit = nil
        chPosition = nil
        chBattery = nil

        powerUpHit = false
        position = 0
        batteryPct = 0

        isConnected = true
        reconnectAttempts = 0
        userInitiatedDisconnect = false
        log("Connected")
        central.stopScan()
        peripheral.discoverServices([CBUUID(string: ESP32Constants.serviceUUID)])
        peripherals.removeAll()
    }

    private func writeBool(_ value: Bool, to characteristic: CBCharacteristic?) {
        guard let ch = characteristic, let p = connected else {
            print("[BLE] writeBool(\(value)) aborted (no char or peripheral)")
            return
        }
        p.writeValue(Data([value ? 1 : 0]), for: ch, type: .withResponse)
    }

    private func log(_ s: String) {
        lastLog = s
        print("[BLE]", s)
    }

    private func scheduleReconnect() {
        guard let target = lastTarget, reconnectAttempts < maxReconnectAttempts else {
            log("Reconnect attempts exhausted; scanning")
            refreshDevices()
            return
        }
        reconnectAttempts += 1
        let delay = DispatchTime.now() + .seconds(1)
        log("Auto-reconnect attempt \(reconnectAttempts) to \(target.name)")
        DispatchQueue.main.asyncAfter(deadline: delay) { [weak self] in
            guard let self else { return }
            self.connected = target.peripheral
            self.central.connect(target.peripheral, options: nil)
        }
    }
}
