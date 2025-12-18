//
//  UDPTransport.swift
//  
//
//  Created by Ryan Paillet on 11/10/25.
//

import Foundation
import Network

final class UDPTransport: RealtimeTransport {
    enum Role: UInt8 {
        case device = 0
        case operatorClient = 1
    }

    private let host: NWEndpoint.Host
    private let port: NWEndpoint.Port
    private let room: String
    private let role: Role
    private let queue = DispatchQueue(label: "udp.transport.q", qos: .userInteractive)
    private var conn: NWConnection?

    var onInboundData: ((Data) -> Void)?

    init(host: String, port: UInt16, room: String, role: Role) {
        self.host = NWEndpoint.Host(host)
        self.port = NWEndpoint.Port(rawValue: port)!
        self.room = room
        self.role = role
    }

    func connect() {
        queue.async {
            let params = NWParameters.udp
            params.allowLocalEndpointReuse = true
            let c = NWConnection(host: self.host, port: self.port, using: params)
            self.conn = c
            c.stateUpdateHandler = { [weak self] st in
                if case .ready = st { self?.receiveLoop() }
            }
            c.start(queue: self.queue)
        }
    }

    func disconnect() {
        queue.async {
            self.conn?.cancel()
            self.conn = nil
        }
    }

    func send(_ data: Data) {
        queue.async {
            guard let conn = self.conn else { return }
            guard let packet = self.wrap(data: data) else {
                print("[UDP] failed to wrap data; room too long?")
                return
            }
            conn.send(content: packet, completion: .contentProcessed { _ in })
        }
    }

    private func receiveLoop() {
        conn?.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] content, _, _, _ in
            if let d = content { self?.onInboundData?(d) }
            self?.receiveLoop()
        }
    }

    private func wrap(data: Data) -> Data? {
        guard let roomData = room.data(using: .utf8), roomData.count <= 255 else { return nil }
        var packet = Data()
        packet.reserveCapacity(2 + roomData.count + data.count)
        packet.append(UInt8(roomData.count))
        packet.append(role.rawValue)
        packet.append(roomData)
        packet.append(data)
        return packet
    }
}
