import Foundation
import CoreBluetooth
import Combine
import UIKit
import NetworkExtension

struct LogEntry: Idfagentifiable {
    let id = UUID()
    let timestamp: String
    let message: String
    let color: UIColor
}

class BleGlassesManager: NSObject, ObservableObject {
    // MARK: - Published State
    @Published var isScanning: Bool = false
    @Published var isConnected: Bool = false
    @Published var statusMessage: String = "Idle"
    @Published var batteryLevel: Int? = nil
    @Published var isCharging: Bool = false
    @Published var latestImage: UIImage? = nil
    @Published var consoleLogs: [LogEntry] = []
    @Published var wifiIP: String? = nil
    
    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    
    // Timers
    private var heartbeatTimer: Timer?
    private var chunkTimeoutTimer: Timer?
    
    // State Flags
    private var isSwitchingToWifi = false
    private var isTakingPhoto = false
    
    // UUIDs
    private let commandServiceUUID = CBUUID(string: "6E40FFF0-B5A3-F393-E0A9-E50E24DCCA9E")
    private let commandWriteUUID   = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private let commandNotifyUUID  = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    
    private let bigDataServiceUUID = CBUUID(string: "DE5BF728-D711-4E47-AF26-65E3012A5DC7")
    private let bigDataWriteUUID   = CBUUID(string: "DE5BF72A-D711-4E47-AF26-65E3012A5DC7")
    private let bigDataNotifyUUID  = CBUUID(string: "DE5BF729-D711-4E47-AF26-65E3012A5DC7")
    
    private var commandWriteChar: CBCharacteristic?
    private var bigDataWriteChar: CBCharacteristic?
    
    // Image Assembly
    private var imageBuffer = Data()
    private var expectedChunks = 0
    private var isTransferring = false
    private var incomingPacketBuffer = Data()
    private var expectedPacketLength: Int = 0
    private var currentChunkIndex = 0
    private var retryCount = 0
    
    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }
    
    private func log(_ msg: String, color: UIColor = .white) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.S"
        let timestamp = formatter.string(from: Date())
        print("\(timestamp) \(msg)")
        DispatchQueue.main.async {
            let entry = LogEntry(timestamp: timestamp, message: msg, color: color)
            self.consoleLogs.append(entry)
            if self.consoleLogs.count > 100 { self.consoleLogs.removeFirst() }
        }
    }
    
    // MARK: - API
    
    func startScan() {
        guard centralManager.state == .poweredOn else { return }
        statusMessage = "Scanning..."
        isScanning = true
        centralManager.scanForPeripherals(withServices: nil, options: nil)
        log("Scanning started...", color: .yellow)
    }
    
    func disconnect() {
        if let p = connectedPeripheral { centralManager.cancelPeripheralConnection(p) }
        cleanup()
    }
    
    func clearLogs() {
        consoleLogs.removeAll()
    }
    
    private func cleanup() {
        stopHeartbeat()
        stopChunkTimeout()
        connectedPeripheral = nil
        isConnected = false
        statusMessage = "Disconnected"
        bigDataWriteChar = nil
        commandWriteChar = nil
        isTransferring = false
        imageBuffer.removeAll()
        incomingPacketBuffer.removeAll()
        batteryLevel = nil
        wifiIP = nil
        isSwitchingToWifi = false
        isTakingPhoto = false
        log("Disconnected", color: .red)
    }

    func sendPhotoCommand() {
        resetTransferState()
        isSwitchingToWifi = false
        isTakingPhoto = true
        
        sendBigDataCommand(cmd: 0x41, payload: [0x02, 0x01, 0x06])
        statusMessage = "Snap Sent..."
        log("📸 Snap Command Sent", color: .cyan)
    }
    
    func enableWifiMode() {
        resetTransferState()
        isTakingPhoto = false
        isSwitchingToWifi = true
        
        // Send Wi-Fi ON Command (0x41 [02, 01, 04])
        forceSendBigDataCommand(cmd: 0x41, payload: [0x02, 0x01, 0x04])
        statusMessage = "Enabling Wi-Fi..."
        log("📶 Sending Wi-Fi ON (Forced)", color: .magenta)
    }
    
    private func joinGlassesWifi(ssid: String, pass: String) {
        log("📱 Joining: \(ssid)", color: .magenta)
        
        let config = NEHotspotConfiguration(ssid: ssid, passphrase: pass, isWEP: false)
        config.joinOnce = true
        
        NEHotspotConfigurationManager.shared.apply(config) { error in
            if let error = error {
                self.log("❌ Wi-Fi Error: \(error.localizedDescription)", color: .red)
            } else {
                self.log("✅ System Prompted for Wi-Fi!", color: .green)
                DispatchQueue.main.async { self.statusMessage = "Wi-Fi Ready" }
            }
        }
    }

    // MARK: - Internal Logic
    
    private func resetTransferState() {
        isTransferring = false
        stopChunkTimeout()
        imageBuffer.removeAll()
        incomingPacketBuffer.removeAll()
        currentChunkIndex = 0
        retryCount = 0
        if heartbeatTimer == nil || !heartbeatTimer!.isValid {
            startHeartbeat()
        }
    }
    
    private func startImageTransfer() {
        if isSwitchingToWifi {
            log("🚫 Ignoring DL (Wi-Fi Priority)", color: .orange)
            return
        }
        if !isTakingPhoto {
             log("🚫 Ignoring DL (Not Taking Photo)", color: .gray)
             return
        }
        
        if isTransferring { return }
        statusMessage = "Downloading..."
        imageBuffer.removeAll()
        isTransferring = true
        currentChunkIndex = 0
        retryCount = 0
        
        stopHeartbeat()
        log("⏸️ Heartbeat Paused", color: .gray)
        log("🚀 Starting Image Download", color: .green)
        
        requestChunk(index: 0, forceResponse: false)
    }
    
    private func sendBigDataCommand(cmd: UInt8, payload: [UInt8]) {
        guard let p = connectedPeripheral, let w = bigDataWriteChar else { return }
        let packet = buildBigDataPacket(command: cmd, payload: payload)
        p.writeValue(packet, for: w, type: .withoutResponse)
    }
    
    private func forceSendBigDataCommand(cmd: UInt8, payload: [UInt8]) {
        guard let p = connectedPeripheral, let w = bigDataWriteChar else { return }
        let packet = buildBigDataPacket(command: cmd, payload: payload)
        p.writeValue(packet, for: w, type: .withResponse)
    }
    
    private func startHeartbeat() {
        stopHeartbeat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
            self.sendHeartbeat()
        }
        // log("💓 Heartbeat started", color: .gray) // Silenced to reduce noise
    }
    
    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }
    
    private func sendHeartbeat() {
        guard !isTransferring else { return }
        guard let p = connectedPeripheral, let w = bigDataWriteChar else { return }
        let packet = buildBigDataPacket(command: 0x45, payload: [0x04, 0x01])
        p.writeValue(packet, for: w, type: .withoutResponse)
    }
    
    private func sendHandshake() {
        guard let p = connectedPeripheral, let w = bigDataWriteChar else { return }
        let packet = buildBigDataPacket(command: 0x49, payload: [0x02, 0x01])
        p.writeValue(packet, for: w, type: .withoutResponse)
        log("🤝 Sent Handshake (0x49)", color: .green)
    }
    
    private func fetchBattery() {
        if let p = connectedPeripheral, let w = bigDataWriteChar {
            let packet = buildBigDataPacket(command: 0x42, payload: [0x00, 0x00])
            p.writeValue(packet, for: w, type: .withoutResponse)
            // log("🔋 Req Battery (BigData)", color: .yellow)
        }
        if let p = connectedPeripheral, let w = commandWriteChar {
            var payload = [UInt8](repeating: 0, count: 16)
            payload[0] = 0x03
            p.writeValue(Data(payload), for: w, type: .withoutResponse)
            // log("🔋 Req Battery (Cmd)", color: .yellow)
        }
    }
    
    private func requestChunk(index: Int, forceResponse: Bool) {
        guard let p = connectedPeripheral, let w = bigDataWriteChar else { return }
        currentChunkIndex = index
        let lowByte = UInt8(index & 0xFF)
        let highByte = UInt8((index >> 8) & 0xFF)
        let packet = buildBigDataPacket(command: 0xFD, payload: [0x01, lowByte, highByte])
        
        startChunkTimeout()
        let delay = forceResponse ? 0.0 : 0.05
        let type: CBCharacteristicWriteType = forceResponse ? .withResponse : .withoutResponse
        
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            p.writeValue(packet, for: w, type: type)
            if index % 5 == 0 || forceResponse {
                self.log("➡️ Req Chunk \(index)\(forceResponse ? " [FORCE]" : "")", color: .gray)
            }
        }
    }
    
    private func startChunkTimeout() {
        stopChunkTimeout()
        chunkTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { _ in
            self.handleChunkTimeout()
        }
    }
    
    private func stopChunkTimeout() {
        chunkTimeoutTimer?.invalidate()
        chunkTimeoutTimer = nil
    }
    
    private func handleChunkTimeout() {
        if retryCount < 5 {
            retryCount += 1
            log("⚠️ Chunk \(currentChunkIndex) Timeout. Hard Retry (\(retryCount)/5)...", color: .orange)
            requestChunk(index: currentChunkIndex, forceResponse: true)
        } else {
            log("❌ Max Retries Exceeded. Resetting.", color: .red)
            statusMessage = "Transfer Failed"
            resetTransferState()
        }
    }
    
    private func buildBigDataPacket(command: UInt8, payload: [UInt8]) -> Data {
        var packet = Data()
        packet.append(0xBC)
        packet.append(command)
        let len = UInt16(payload.count)
        packet.append(UInt8(len & 0xFF))
        packet.append(UInt8((len >> 8) & 0xFF))
        let crc = calculateCRC16Modbus(payload)
        packet.append(UInt8(crc & 0xFF))
        packet.append(UInt8((crc >> 8) & 0xFF))
        packet.append(contentsOf: payload)
        return packet
    }
    
    private func calculateCRC16Modbus(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                if (crc & 0x0001) != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc = crc >> 1
                }
            }
        }
        return crc
    }
}

extension BleGlassesManager: CBCentralManagerDelegate, CBPeripheralDelegate {
    
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { log("Bluetooth Powered On", color: .green) }
        else { log("Bluetooth State: \(central.state.rawValue)", color: .red) }
    }
    
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? "Unknown"
        if name.hasPrefix("E03_"), connectedPeripheral == nil {
            log("Found \(name), Connecting...", color: .yellow)
            central.stopScan()
            connectedPeripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
        }
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        isConnected = true
        statusMessage = "Connected"
        log("Connected to \(peripheral.name ?? "Device")", color: .green)
        peripheral.discoverServices(nil)
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services { peripheral.discoverCharacteristics(nil, for: service) }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for char in chars {
            if service.uuid == commandServiceUUID {
                if char.uuid == commandWriteUUID {
                    commandWriteChar = char
                    self.fetchBattery()
                }
                if char.uuid == commandNotifyUUID { peripheral.setNotifyValue(true, for: char) }
            }
            if service.uuid == bigDataServiceUUID {
                if char.uuid == bigDataWriteUUID {
                    bigDataWriteChar = char
                    log("✅ BigData Ready", color: .green)
                    self.sendHandshake()
                    self.fetchBattery()
                    self.startHeartbeat()
                }
                if char.uuid == bigDataNotifyUUID { peripheral.setNotifyValue(true, for: char) }
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        
        if characteristic.service?.uuid == commandServiceUUID {
             if data.count > 0 && data.count < 5 {
                 let val = Int(data[0])
                 if val > 0 && val <= 100 {
                     DispatchQueue.main.async { self.batteryLevel = val }
                     // log("🔋 Battery Level: \(val)%", color: .green)
                 }
             }
        }
        
        if characteristic.service?.uuid == bigDataServiceUUID {
            processIncomingData(data)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error { log("❌ Write Failed: \(error.localizedDescription)", color: .red) }
    }
    
    private func processIncomingData(_ data: Data) {
        if data.count > 3 && data[0] == 0xBC {
            incomingPacketBuffer = data
            let payloadLen = Int(data[2]) + (Int(data[3]) << 8)
            expectedPacketLength = 6 + payloadLen
        } else {
            incomingPacketBuffer.append(data)
        }
        
        if incomingPacketBuffer.count >= expectedPacketLength && expectedPacketLength > 0 {
            handleCompletePacket(incomingPacketBuffer)
            incomingPacketBuffer.removeAll()
            expectedPacketLength = 0
        }
    }
    
    private func handleCompletePacket(_ data: Data) {
        guard data.count > 1 else { return }
        let cmd = data[1]
        
        if cmd == 0x73 {
            let eventType = data[6]
            if eventType == 0x01 {
                log("📸 Snap Confirmed", color: .cyan)
                if !isSwitchingToWifi {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.startImageTransfer() }
                } else {
                    log("🚫 Ignoring Snap (Wi-Fi Priority)", color: .orange)
                }
            }
            else if eventType == 0x02 {
                log("🚀 Thumbnail Ready", color: .cyan)
                if !isSwitchingToWifi {
                    startImageTransfer()
                } else {
                    log("🚫 Ignoring DL (Wi-Fi Priority)", color: .orange)
                }
            }
            else if eventType == 0x05 {
                let level = Int(data[7])
                DispatchQueue.main.async { self.batteryLevel = level }
                // log("🔋 Battery: \(level)%", color: .green)
            }
            // Silence Temperature (Event 11)
            else if eventType == 0x0B {
                // Do nothing
            }
            else if eventType == 0x08 {
                // Original Event 8 handler (if it ever comes)
            }
            else {
                log("❓ Event: \(eventType)", color: .orange)
            }
        }
        // 0x41 Response: Wi-Fi Config (The big one!)
        else if cmd == 0x41 {
            log("📶 Wi-Fi Config Received!", color: .magenta)
            // Parse Packet: [Header(6) Echo(3) Status(1) LenSSID(2) LenPass(2) SSID... Pass...]
            // Indices based on your log:
            // 0-5: Header
            // 6-8: Echo (02 01 04)
            // 9: Status (01)
            // 10-11: SSID Len (0x10 0x00 -> 16)
            // 12-13: Pass Len (0x09 0x00 -> 9)
            // 14...: SSID
            
            if data.count > 14 {
                let ssidLen = Int(data[10]) + (Int(data[11]) << 8)
                let passLen = Int(data[12]) + (Int(data[13]) << 8)
                
                let ssidStart = 14
                let passStart = 14 + ssidLen
                
                if data.count >= passStart + passLen {
                    let ssidData = data.subdata(in: ssidStart..<ssidStart+ssidLen)
                    let passData = data.subdata(in: passStart..<passStart+passLen)
                    
                    if let ssid = String(data: ssidData, encoding: .utf8),
                       let pass = String(data: passData, encoding: .utf8) {
                        
                        log("🆔 SSID: \(ssid)", color: .magenta)
                        log("🔑 PASS: \(pass)", color: .magenta)
                        
                        // TRIGGER JOIN
                        joinGlassesWifi(ssid: ssid, pass: pass)
                    }
                }
            }
        }
        // Handshake Echo
        else if cmd == 0x49 {
            log("✅ Handshake Confirmed", color: .green)
        }
        else if cmd == 0x42 {
            if data.count > 6 {
                let val = Int(data[6])
                DispatchQueue.main.async { self.batteryLevel = val }
            }
        }
        else if cmd == 0xFD {
            handleImageChunk(data)
        }
    }
    
    private func handleImageChunk(_ data: Data) {
        stopChunkTimeout()
        retryCount = 0
        guard data.count > 11 else { return }
        let totalChunks = Int(data[7]) + (Int(data[8]) << 8)
        let chunkIndex = Int(data[9]) + (Int(data[10]) << 8)
        let chunkData = data.subdata(in: 11..<data.count)
        
        if chunkIndex == 0 {
            log("📥 Start DL: \(totalChunks) chunks", color: .cyan)
            imageBuffer.removeAll()
            expectedChunks = totalChunks
        }
        
        imageBuffer.append(chunkData)
        
        let nextIndex = chunkIndex + 1
        if nextIndex < totalChunks {
            requestChunk(index: nextIndex, forceResponse: false)
        } else {
            finishTransfer()
        }
    }
    
    private func finishTransfer() {
        isTransferring = false
        stopChunkTimeout()
        log("✅ Transfer Done: \(imageBuffer.count) bytes", color: .green)
        startHeartbeat()
        log("▶️ Heartbeat Resumed", color: .gray)
        
        let footer = imageBuffer.suffix(2).map { String(format: "%02X", $0) }.joined()
        if footer != "FFD9" {
            imageBuffer.append(contentsOf: [0xFF, 0xD9])
        }
        
        if let img = UIImage(data: imageBuffer) {
            log("🖼️ Image Created!", color: .green)
            DispatchQueue.main.async { self.latestImage = img }
            statusMessage = "Image Received!"
        } else {
            log("❌ Decode Failed", color: .red)
            statusMessage = "Decode Error"
        }
    }
}
