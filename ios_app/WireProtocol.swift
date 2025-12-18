//
//  WireProtocol.swift
//  
//
//  Created by Ryan Paillet on 11/10/25.
//

import Foundation

// MARK: - Minimal binary protocol (little-endian)
//
// Telemetry frame (client -> server), type 0x01:
// [0]    type = 0x01
// [1..4] seq (UInt32 LE)
// [5..8] monotonicMillis (UInt32 LE)    // relative time on device for ordering
// [9]    flags (bit0 = powerUpHit)
// [10]   batteryPct (UInt8)
// [11..12] position (Int16 LE)
//
// Command frame (server -> client), type 0x10:
// [0] type = 0x10
// [1] cmd  (UInt8)
// [2] val  (UInt8)  // 0 or 1

enum WireType: UInt8 { case telemetry = 0x01, command = 0x10 }

enum CommandKind: UInt8 {
    case left  = 0x01
    case right = 0x02
    case brake = 0x03
    case power = 0x04     // pulse 1→0 if val==1 (boost)
    case slowDown = 0x05  // apply slow-down for a duration
}

struct TelemetryFrame {
    var seq: UInt32
    var monotonicMillis: UInt32
    var powerUpHit: Bool
    var batteryPct: UInt8
    var position: Int16

    /// Encode telemetry without an ID (backward compatible).
    func encode() -> Data { encodeWithDeviceId(nil) }

    /// Encode telemetry and append a stable device identifier so the server can distinguish
    /// devices even when the proxy changes source ports/IPs.
    func encodeWithDeviceId(_ deviceId: Data?) -> Data {
        var d = Data(capacity: 13)
        d.append(WireType.telemetry.rawValue)
        var s = seq.littleEndian
        var t = monotonicMillis.littleEndian
        withUnsafeBytes(of: &s) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: &t) { d.append(contentsOf: $0) }
        d.append(powerUpHit ? 1 : 0)
        d.append(batteryPct)
        var p = position.littleEndian
        withUnsafeBytes(of: &p) { d.append(contentsOf: $0) }
        if let deviceId, !deviceId.isEmpty {
            // Add a length prefix to allow future parsing without breaking existing layout.
            let clampedLen = UInt8(min(deviceId.count, 255))
            d.append(clampedLen)
            d.append(deviceId.prefix(Int(clampedLen)))
        }
        return d
    }
}

struct CommandFrame {
    var kind: CommandKind
    var value: Bool

    static func decode(_ data: Data) -> CommandFrame? {
        guard data.count >= 3, data[0] == WireType.command.rawValue else { return nil }
        guard let kind = CommandKind(rawValue: data[1]) else { return nil }
        return CommandFrame(kind: kind, value: data[2] != 0)
    }

    static func make(kind: CommandKind, value: Bool) -> Data {
        var d = Data()
        d.append(WireType.command.rawValue)
        d.append(kind.rawValue)
        d.append(value ? 1 : 0)
        return d
    }

    /// Optional variant that appends a device id so the server can route the slow-down to the right car.
    static func makeWithDeviceId(kind: CommandKind, value: Bool, deviceId: Data?) -> Data {
        var d = make(kind: kind, value: value)
        if let deviceId, !deviceId.isEmpty {
            let len = UInt8(min(deviceId.count, 255))
            d.append(len)
            d.append(deviceId.prefix(Int(len)))
        }
        return d
    }
}

// MARK: - Clock helper
@inline(__always) func monotonicMillis() -> UInt32 {
    let ns = DispatchTime.now().uptimeNanoseconds
    return UInt32((ns / 1_000_000) & 0xFFFF_FFFF)
}
