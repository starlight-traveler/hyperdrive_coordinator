import SwiftUI

@main
struct HyperdriveApp: App {
    @StateObject private var ble = BLEManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ble)
                .onAppear {
                    print("[APP] HyperdriveApp using BLE instance =", ObjectIdentifier(ble))
                }
        }
    }
}
