import SwiftUI

struct ContentView: View {
    @StateObject private var ble = BleGlassesManager()

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {

                // --- Status Area ---
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(ble.isConnected ? Color.green : Color.red)
                            .frame(width: 12, height: 12)
                        Text(ble.isConnected ? "Connected" : "Disconnected")
                            .font(.headline)
                    }
                    
                    if ble.isConnected {
                        HStack {
                            Image(systemName: "battery.100")
                            Text("\(ble.batteryLevel ?? 0)%")
                        }
                        .font(.subheadline)
                        .foregroundColor(.green)
                    }
                    
                    // Show Wi-Fi IP if available
                    if let ip = ble.wifiIP {
                        Text("📡 Wi-Fi IP: \(ip)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(.purple)
                            .padding(4)
                            .background(Color.purple.opacity(0.2))
                            .cornerRadius(4)
                    }
                }
                .padding(.top, 10)

                // --- Image Area ---
                if let image = ble.latestImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(height: 240)
                        .cornerRadius(12)
                        .shadow(radius: 4)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(style: StrokeStyle(lineWidth: 1, dash: [6]))
                            .foregroundColor(.secondary)
                        Text("No image yet")
                            .foregroundColor(.secondary)
                    }
                    .frame(height: 240)
                    .padding(.horizontal)
                }

                // --- Buttons ---
                HStack(spacing: 16) {
                    // Take Photo Button
                    Button(action: {
                        ble.isConnected ? ble.sendPhotoCommand() : ble.startScan()
                    }) {
                        VStack {
                            Image(systemName: "camera.fill")
                            Text("Snap")
                        }
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(ble.isConnected ? Color.blue : Color.orange)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                    }

                    if ble.isConnected {
                        // Album / Wi-Fi Button
                        Button(action: {
                            ble.enableWifiMode()
                        }) {
                            VStack {
                                Image(systemName: "wifi")
                                Text("Album")
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.purple)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                        }
                    }
                }
                .padding(.horizontal)
                
                if ble.isConnected {
                    Button("Disconnect", role: .destructive) {
                        ble.disconnect()
                    }
                    .padding(.top, 4)
                }

                Divider()

                // --- LIVE CONSOLE ---
                VStack(alignment: .leading) {
                    HStack {
                        Text("LIVE LOGS")
                            .font(.caption)
                            .fontWeight(.bold)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Clear") { ble.clearLogs() }
                            .font(.caption)
                    }
                    .padding(.horizontal)
                    
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(ble.consoleLogs) { log in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(log.timestamp)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundColor(.gray)
                                        Text(log.message)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(Color(log.color))
                                            .multilineTextAlignment(.leading)
                                    }
                                    .id(log.id)
                                }
                            }
                            .padding(8)
                        }
                        .background(Color.black)
                        .cornerRadius(8)
                        .onChange(of: ble.consoleLogs.count) { _ in
                            if let last = ble.consoleLogs.last {
                                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                            }
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.bottom)
            }
            .navigationTitle("JailBreak")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
    
    func batteryIcon(for level: Int?) -> String {
        guard let level = level else { return "battery.0" }
        return level > 80 ? "battery.100" : "battery.50"
    }
    
    func batteryColor(for level: Int?) -> Color {
        guard let level = level else { return .gray }
        return level > 20 ? .green : .red
    }
}
