import Foundation
import CoreBluetooth
import ExternalAccessory
import Combine

final class HardwareDiagnosticsManager: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var bluetoothStateText = "Инициализация..."
    @Published var isScanningBLE = false
    @Published var bleDevices: [BLEDeviceRecord] = []
    @Published var eaAccessories: [EAAccessory] = []

    private var centralManager: CBCentralManager?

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
        centralManager?.stopScan()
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
        bleDevices.removeAll()
        cm.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        isScanningBLE = true
    }

    func stopBLEScan() {
        centralManager?.stopScan()
        isScanningBLE = false
    }

    func refreshExternalAccessories() {
        eaAccessories = EAAccessoryManager.shared().connectedAccessories
    }

    @objc private func handleEABusChange() {
        DispatchQueue.main.async {
            self.refreshExternalAccessories()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothStateText = stateDescription(central.state)
        if central.state == .poweredOn {
            startBLEScan()
        } else {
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

        let record = BLEDeviceRecord(
            id: peripheral.identifier,
            name: localName,
            rssi: RSSI.intValue,
            serviceUUIDs: services,
            manufacturerDataHex: mfgHex,
            isConnectable: connectable,
            lastSeen: Date()
        )

        if let idx = bleDevices.firstIndex(where: { $0.id == peripheral.identifier }) {
            bleDevices[idx] = record
        } else {
            bleDevices.append(record)
        }
        bleDevices.sort { $0.rssi > $1.rssi }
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
