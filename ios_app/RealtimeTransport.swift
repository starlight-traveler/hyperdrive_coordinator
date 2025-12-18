//
//  RealtimeTransport.swift
//  
//
//  Created by Ryan Paillet on 11/10/25.
//

import Foundation

protocol RealtimeTransport: AnyObject {
    var onInboundData: ((Data) -> Void)? { get set }
    func connect()
    func disconnect()
    func send(_ data: Data)
}
