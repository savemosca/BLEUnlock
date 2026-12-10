import Foundation
import CoreBluetooth

let DeviceInformation = CBUUID(string:"180A")
let ManufacturerName = CBUUID(string:"2A29")
let ModelName = CBUUID(string:"2A24")
let ExposureNotification = CBUUID(string:"FD6F")

func getMACFromUUID(_ uuid: String) -> String? {
    guard let plist = NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.Bluetooth.plist") else { return nil }
    guard let cbcache = plist["CoreBluetoothCache"] as? NSDictionary else { return nil }
    guard let device = cbcache[uuid] as? NSDictionary else { return nil }
    return device["DeviceAddress"] as? String
}

func getNameFromMAC(_ mac: String) -> String? {
    guard let plist = NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.Bluetooth.plist") else { return nil }
    guard let devcache = plist["DeviceCache"] as? NSDictionary else { return nil }
    guard let device = devcache[mac] as? NSDictionary else { return nil }
    if let name = device["Name"] as? String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed == "" { return nil }
        return trimmed
    }
    return nil
}

class Device: NSObject {
    let uuid : UUID!
    var peripheral : CBPeripheral?
    var manufacture : String?
    var model : String?
    var advData: Data?
    var rssi: Int = 0
    var scanTimer: Timer?
    var macAddr: String?
    var blName: String?
    private var systemInfoLoaded = false

    // The description is rebuilt on every advertisement while scanning, so query the
    // system Bluetooth databases and plist only once per device.
    private func loadSystemInfo() {
        guard !systemInfoLoaded else { return }
        systemInfoLoaded = true
        if let info = getLEDeviceInfoFromUUID(uuid.description) {
            blName = info.name
            macAddr = info.macAddr
        }
        if macAddr == nil {
            macAddr = getMACFromUUID(uuid.description)
        }
        if let mac = macAddr, blName == nil {
            blName = getNameFromMAC(mac)
        }
    }

    override var description: String {
        get {
            loadSystemInfo()
            if macAddr != nil {
                if let name = blName {
                    // If it's just "iPhone" or "iPad", there's a chance we can get the model name in the following code
                    if name != "iPhone" && name != "iPad" {
                        return name
                    }
                }
            }
            if let manu = manufacture {
                if let mod = model {
                    if manu == "Apple Inc." && appleDeviceNames[mod] != nil {
                        return appleDeviceNames[mod]!
                    }
                    return String(format: "%@/%@", manu, mod)
                } else {
                    return manu
                }
            }
            if let name = peripheral?.name {
                if name.trimmingCharacters(in: .whitespaces).count != 0 {
                    return name
                }
            }
            if let mod = model {
                return mod
            }
            // iBeacon
            if let data = advData {
                let adv = [UInt8](data)
                // Apple company ID 0x004C (little endian), iBeacon type 0x02, length 0x15.
                if adv.count >= 25 && adv[0...3] == [0x4c, 0x00, 0x02, 0x15] {
                    let major = UInt16(adv[20]) << 8 | UInt16(adv[21])
                    let minor = UInt16(adv[22]) << 8 | UInt16(adv[23])
                    let tx = Int8(bitPattern: adv[24])
                    let distance = pow(10, Double(Int(tx) - rssi)/20.0)
                    let d = String(format:"%.1f", distance)
                    return "iBeacon [\(major), \(minor)] \(d)m"
                }
            }
            if let name = blName {
                return name
            }
            if let mac = macAddr {
                return mac // better than uuid
            }
            return uuid.description
        }
    }

    init(uuid _uuid: UUID) {
        uuid = _uuid
    }
}

protocol BLEDelegate {
    func newDevice(device: Device)
    func updateDevice(device: Device)
    func removeDevice(device: Device)
    func updateRSSI(rssi: Int?, active: Bool)
    func updatePresence(presence: Bool, reason: String)
    func bluetoothPowerWarn()
}

class BLE: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let UNLOCK_DISABLED = ProximityMonitor.unlockDisabled
    let LOCK_DISABLED = ProximityMonitor.lockDisabled
    var centralMgr : CBCentralManager!
    var devices : [UUID : Device] = [:]
    var delegate: BLEDelegate?
    var scanMode = false
    var monitoredUUID: UUID?
    var monitoredPeripheral: CBPeripheral?
    private let proximity = ProximityMonitor()
    var presence: Bool { proximity.presence }
    var lockRSSI: Int {
        get { proximity.lockRSSI }
        set { proximity.lockRSSI = newValue }
    }
    var unlockRSSI: Int {
        get { proximity.unlockRSSI }
        set { proximity.unlockRSSI = newValue }
    }
    var proximityTimeout: TimeInterval {
        get { proximity.proximityTimeout }
        set { proximity.proximityTimeout = newValue }
    }
    var signalTimeout: TimeInterval {
        get { proximity.signalTimeout }
        set { proximity.signalTimeout = newValue }
    }
    var lastReadAt = 0.0
    var powerWarn = true
    var passiveMode = false
    var thresholdRSSI = -70
    var activeModeTimer : Timer? = nil
    var connectionTimer : Timer? = nil

    func scanForPeripherals() {
        guard centralMgr.state == .poweredOn, !systemSleeping, !centralMgr.isScanning else { return }
        centralMgr.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        //print("Start scanning")
    }

    func startScanning() {
        scanMode = true
        scanForPeripherals()
    }

    func stopScanning() {
        scanMode = false
        // Passive monitoring keeps scanning; nothing else needs it.
        if activeModeTimer != nil || monitoredUUID == nil {
            centralMgr.stopScan()
        }
    }

    func setPassiveMode(_ mode: Bool) {
        passiveMode = mode
        if passiveMode {
            activeModeTimer?.invalidate()
            activeModeTimer = nil
            if let p = monitoredPeripheral {
                centralMgr.cancelPeripheralConnection(p)
            }
        }
        scanForPeripherals()
    }

    private var systemSleeping = false

    private func cancelConnectionTimers() {
        activeModeTimer?.invalidate()
        activeModeTimer = nil
        connectionTimer?.invalidate()
        connectionTimer = nil
        lastReadAt = 0
    }

    func startMonitor(uuid: UUID) {
        cancelConnectionTimers()
        if let p = monitoredPeripheral {
            centralMgr.cancelPeripheralConnection(p)
        }
        monitoredUUID = uuid
        monitoredPeripheral = nil
        proximity.start()
        if systemSleeping {
            proximity.suspend()
        } else if centralMgr.state == .poweredOff || centralMgr.state == .unauthorized || centralMgr.state == .unsupported {
            proximity.bluetoothUnavailable()
        }
        scanForPeripherals()
    }

    func suspendMonitoring() {
        systemSleeping = true
        proximity.suspend()
        cancelConnectionTimers()
        guard centralMgr.state == .poweredOn else { return }
        centralMgr.stopScan()
        if let p = monitoredPeripheral {
            centralMgr.cancelPeripheralConnection(p)
        }
    }

    func resumeMonitoring() {
        systemSleeping = false
        proximity.resume()
        // Bluetooth is often still powering up right after wake. Its next state change is
        // handled below, and the signal timeout reports the device lost if it stays off.
        scanForPeripherals()
    }

    // Calls `completion` with whether the device is within lock range once a fresh reading is known.
    func whenInRangeKnown(timeout: TimeInterval, _ completion: @escaping (Bool) -> Void) {
        proximity.whenRangeKnown(timeout: timeout, completion)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            print("Bluetooth powered on")
            proximity.bluetoothAvailable()
            if activeModeTimer == nil { scanForPeripherals() }
            powerWarn = false
        case .resetting:
            // The system Bluetooth service restarted and will report its state again shortly.
            // Keep the presence; the signal timeout still reports the device lost if it does not recover.
            print("Bluetooth resetting")
            cancelConnectionTimers()
            monitoredPeripheral = nil
        case .poweredOff, .unauthorized, .unsupported:
            print("Bluetooth unavailable")
            cancelConnectionTimers()
            if central.state != .poweredOff {
                // Peripherals become invalid when the state drops below powered off.
                monitoredPeripheral = nil
            }
            proximity.bluetoothUnavailable()
            if central.state == .poweredOff && powerWarn && !systemSleeping {
                powerWarn = false
                delegate?.bluetoothPowerWarn()
            }
        default:
            break
        }
    }

    func resetScanTimer(device: Device) {
        device.scanTimer?.invalidate()
        device.scanTimer = Timer.scheduledTimer(withTimeInterval: signalTimeout, repeats: false, block: { _ in
            self.delegate?.removeDevice(device: device)
            if let p = device.peripheral, p != self.monitoredPeripheral {
                self.centralMgr.cancelPeripheralConnection(p)
            }
            self.devices.removeValue(forKey: device.uuid)
        })
        if let timer = device.scanTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func connectMonitoredPeripheral() {
        guard !systemSleeping, !passiveMode, centralMgr.state == .poweredOn, let p = monitoredPeripheral else { return }

        // Idk why but this works like a charm when 'didConnect' won't get called.
        // However, this generates warnings in the log.
        p.readRSSI()

        guard p.state == .disconnected else { return }
        print("Connecting")
        centralMgr.connect(p, options: nil)
        connectionTimer?.invalidate()
        connectionTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false, block: { _ in
            if p.state == .connecting {
                print("Connection timeout")
                self.centralMgr.cancelPeripheralConnection(p)
            }
        })
        RunLoop.main.add(connectionTimer!, forMode: .common)
    }

    //MARK:- CBCentralManagerDelegate start

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber)
    {
        let rssi = RSSI.intValue
        guard !systemSleeping, centralMgr.state == .poweredOn, ProximityMonitor.isValidRSSI(rssi) else { return }
        if let uuid = monitoredUUID {
            if peripheral.identifier.description == uuid.description {
                if monitoredPeripheral == nil {
                    monitoredPeripheral = peripheral
                }
                if activeModeTimer == nil {
                    //print("Discover \(rssi)dBm")
                    proximity.receiveRSSI(rssi)
                    if !passiveMode {
                        connectMonitoredPeripheral()
                    }
                }
            }
        }

        if (scanMode) {
            if let uuids = advertisementData["kCBAdvDataServiceUUIDs"] as? [CBUUID] {
                for uuid in uuids {
                    if uuid == ExposureNotification {
                        //print("Device \(peripheral.identifier) Exposure Notification")
                        return
                    }
                }
            }
            let dev = devices[peripheral.identifier]
            var device: Device
            if (dev == nil) {
                device = Device(uuid: peripheral.identifier)
                guard rssi >= thresholdRSSI else { return }
                device.peripheral = peripheral
                device.rssi = rssi
                device.advData = advertisementData["kCBAdvDataManufacturerData"] as? Data
                devices[peripheral.identifier] = device
                central.connect(peripheral, options: nil)
                delegate?.newDevice(device: device)
            } else {
                device = dev!
                device.rssi = rssi
                delegate?.updateDevice(device: device)
            }
            resetScanTimer(device: device)
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didConnect peripheral: CBPeripheral)
    {
        guard !systemSleeping, central.state == .poweredOn,
              scanMode || (peripheral == monitoredPeripheral && !passiveMode) else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.delegate = self
        if scanMode {
            peripheral.discoverServices([DeviceInformation])
        }
        if peripheral == monitoredPeripheral && !passiveMode {
            print("Connected")
            connectionTimer?.invalidate()
            connectionTimer = nil
            peripheral.readRSSI()
        }
    }

    //MARK:CBCentralManagerDelegate end -
    
    //MARK:- CBPeripheralDelegate start

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard peripheral == monitoredPeripheral, error == nil else { return }
        let rssi = RSSI.intValue
        guard !systemSleeping, centralMgr.state == .poweredOn, ProximityMonitor.isValidRSSI(rssi) else { return }
        //print("readRSSI \(rssi)dBm")
        proximity.receiveRSSI(rssi)
        lastReadAt = ProcessInfo.processInfo.systemUptime

        if activeModeTimer == nil && !passiveMode {
            print("Entering active mode")
            if !scanMode {
                centralMgr.stopScan()
            }
            activeModeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true, block: { _ in
                if ProcessInfo.processInfo.systemUptime > self.lastReadAt + 10 {
                    print("Falling back to passive mode")
                    self.centralMgr.cancelPeripheralConnection(peripheral)
                    self.activeModeTimer?.invalidate()
                    self.activeModeTimer = nil
                    self.scanForPeripherals()
                } else if peripheral.state == .connected {
                    peripheral.readRSSI()
                } else {
                    self.connectMonitoredPeripheral()
                }
            })
            RunLoop.main.add(activeModeTimer!, forMode: .common)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverServices error: Error?) {
        if let services = peripheral.services {
            for service in services {
                if service.uuid == DeviceInformation {
                    peripheral.discoverCharacteristics([ManufacturerName, ModelName], for: service)
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?)
    {
        if let chars = service.characteristics {
            for chara in chars {
                if chara.uuid == ManufacturerName || chara.uuid == ModelName {
                    peripheral.readValue(for:chara)
                }
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?)
    {
        if let value = characteristic.value {
            let str: String? = String(data: value, encoding: .utf8)
            if let s = str {
                if let device = devices[peripheral.identifier] {
                    if characteristic.uuid == ManufacturerName {
                        device.manufacture = s
                        delegate?.updateDevice(device: device)
                    }
                    if characteristic.uuid == ModelName {
                        device.model = s
                        delegate?.updateDevice(device: device)
                    }
                    if device.manufacture != nil && device.model != nil && device.peripheral != monitoredPeripheral {
                        centralMgr.cancelPeripheralConnection(peripheral)
                    }
                }
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral,
                    didModifyServices invalidatedServices: [CBService])
    {
        peripheral.discoverServices([DeviceInformation])
    }
    //MARK:CBPeripheralDelegate end -

    override init() {
        super.init()
        proximity.onRSSI = { [weak self] rssi in
            guard let self = self else { return }
            self.delegate?.updateRSSI(rssi: rssi, active: self.activeModeTimer != nil)
        }
        proximity.onPresenceChanged = { [weak self] present, reason in
            self?.delegate?.updatePresence(presence: present, reason: reason)
        }
        centralMgr = CBCentralManager(delegate: self, queue: nil)
    }
}
