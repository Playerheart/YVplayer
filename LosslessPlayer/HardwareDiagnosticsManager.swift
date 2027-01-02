import Foundation
import CoreBluetooth
import ExternalAccessory
import Combine

final class HardwareDiagnosticsManager: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var bluetoothStateText = "Инициализация..."
    @Published var isScanningBLE = false
    @Published var bleDevices: [BLEDeviceRecord] = []
    @Published var eaAccessories: [EAAccessory] = []
    @Published var hideUnnamedBLEDevices = false {
        didSet {
            flushPendingBLEDevices()
        }
    }

    private var centralManager: CBCentralManager?
    private var pendingBLEDevices: [UUID: BLEDeviceRecord] = [:]
    private var flushTimer: Timer?
    private var scanTimeoutWorkItem: DispatchWorkItem?
    private let flushInterval: TimeInterval = 0.5
    private let scanTimeoutSeconds: TimeInterval = 30.0

    override init() {
        super.init()
        refreshExternalAccessories()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEABusChange),
            name: .EAAccessoryDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEABusChange),
            name: .EAAccessoryDidDisconnect,
            object: nil
        )
        EAAccessoryManager.shared().registerForLocalNotifications()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        EAAccessoryManager.shared().unregisterForLocalNotifications()
        stopBLEScan()
    }

    func startBLEScan() {
        if centralManager == nil {
            centralManager = CBCentralManager(delegate: self, queue: .main)
            return
        }
        guard let cm = centralManager, cm.state == .poweredOn else {
            bluetoothStateText = stateDescription(centralManager?.state ?? .unknown)
            return
        }
        stopScanTimers()
        pendingBLEDevices.removeAll()
        bleDevices.removeAll()
        cm.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        isScanningBLE = true
        scheduleScanTimers()
    }

    func stopBLEScan() {
        stopScanTimers()
        centralManager?.stopScan()
        isScanningBLE = false
        flushPendingBLEDevices()
    }

    func refreshExternalAccessories() {
        eaAccessories = EAAccessoryManager.shared().connectedAccessories
    }

    @objc private func handleEABusChange() {
        DispatchQueue.main.async {
            self.refreshExternalAccessories()
        }
    }

    private func scheduleScanTimers() {
        flushTimer = Timer.scheduledTimer(withTimeInterval: flushInterval, repeats: true) { [weak self] _ in
            self?.flushPendingBLEDevices()
        }

        let workItem = DispatchWorkItem { [weak self] in
            self?.stopBLEScan()
        }
        scanTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + scanTimeoutSeconds, execute: workItem)
    }

    private func stopScanTimers() {
        flushTimer?.invalidate()
        flushTimer = nil
        scanTimeoutWorkItem?.cancel()
        scanTimeoutWorkItem = nil
    }

    private func flushPendingBLEDevices() {
        let filtered = pendingBLEDevices.values.filter { record in
            !hideUnnamedBLEDevices || record.name != "Без имени"
        }
        bleDevices = filtered.sorted { $0.rssi > $1.rssi }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothStateText = stateDescription(central.state)
        if central.state == .poweredOn {
            startBLEScan()
        } else {
            stopScanTimers()
            isScanningBLE = false
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? "Без имени"
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?
            .map { $0.uuidString } ?? []
        let mfgHex: String
        if let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            mfgHex = mfgData.map { String(format: "%02X", $0) }.joined(separator: " ")
        } else {
            mfgHex = "скрыто / отсутствует"
        }
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? false

        pendingBLEDevices[peripheral.identifier] = BLEDeviceRecord(
            id: peripheral.identifier,
            name: localName,
            rssi: RSSI.intValue,
            serviceUUIDs: services,
            manufacturerDataHex: mfgHex,
            isConnectable: connectable,
            lastSeen: Date()
        )
    }

    private func stateDescription(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "Включён (доступ открыт)"
        case .poweredOff: return "Bluetooth выключен"
        case .unauthorized: return "Нет разрешения Bluetooth"
        case .unsupported: return "Не поддерживается"
        case .resetting: return "Перезапуск стека"
        case .unknown: return "Неизвестно"
        @unknown default: return "Неизвестное состояние"
        }
    }
}
