import CoreBluetooth

/// Only look at the TV's existing connections. No radio scan, writes, pairing,
/// subscriptions, or device names and identifiers in the log.
final class ConnectedRemote: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager?
    private var remote: CBPeripheral?
    private var lastResult = ""
    private let onEvent: (String) -> Void
    private var ready: (() -> Void)?

    private let identify: Bool
    private var identified = false
    private let info = CBUUID(string: "180A")
    private let model = CBUUID(string: "2A24")
    private let product = CBUUID(string: "2A50")

    init(identify: Bool = false, onEvent: @escaping (String) -> Void) {
        self.identify = identify
        self.onEvent = onEvent
    }

    func start(ready: @escaping () -> Void) {
        self.ready = ready
        central = CBCentralManager(delegate: self, queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        switch central.state {
        case .unknown, .resetting: return
        case .poweredOn: check()
        case .unauthorized: onEvent("Bluetooth permission unavailable")
        case .poweredOff: onEvent("Bluetooth off")
        case .unsupported: onEvent("Core Bluetooth unsupported")
        @unknown default: onEvent("Bluetooth state unknown")
        }
        ready?()
        ready = nil
    }

    func check() {
        guard let central, central.state == .poweredOn else { return }
        // Standard battery, device information, human interface, microphone
        // control, audio stream control and published audio capability services.
        let device = ["180F", "180A", "1812"].map { CBUUID(string: $0) }
        let audio = ["184D", "184E", "1850"].map { CBUUID(string: $0) }
        let accessories = central.retrieveConnectedPeripherals(withServices: device)
        let microphones = central.retrieveConnectedPeripherals(withServices: audio)
        let remotes = Set(accessories + microphones).filter {
            let name = ($0.name ?? "").lowercased().replacingOccurrences(of: " ", with: "")
            return name == "siriremote" || name == "appletvremote"
        }
        let result = "Bluetooth matches · general \(accessories.count) · audio \(microphones.count) · named remote \(remotes.count)"
        if result != lastResult {
            lastResult = result
            onEvent(result)
        }
        guard remote == nil else { return }
        let target: CBPeripheral
        if remotes.count == 1, let named = remotes.first {
            identified = true
            target = named
        } else if identify, accessories.count == 1, let candidate = accessories.first,
                  central.retrieveConnectedPeripherals(withServices: [info]).contains(candidate),
                  central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "180F")]).contains(candidate) {
            // Some Apple remotes lack a descriptive name. Only request the
            // standard product info from a single battery-powered candidate.
            target = candidate
        } else { return }
        remote = target
        target.delegate = self
        central.connect(target)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === remote else { return }
        peripheral.discoverServices(identified ? nil : [info])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if peripheral === remote { onEvent("No app connection to remote") }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === remote else { return }
        if error != nil { onEvent("Remote service list unavailable"); return }
        if !identified {
            guard let service = peripheral.services?.first(where: { $0.uuid == info }) else {
                onEvent("No public device information")
                return
            }
            peripheral.discoverCharacteristics([model, product], for: service)
            return
        }
        let services = peripheral.services ?? []
        let standard = services.map { $0.uuid.uuidString }.filter { $0.count == 4 }
        onEvent("Remote services · standard \(standard.joined(separator: ", "))")
        if identify {
            // Service type IDs are shared by every device offering the same
            // service. Never save a peripheral ID or any characteristic data.
            for service in services where service.uuid.uuidString.count > 4 {
                onEvent("Service type \(service.uuid.uuidString)")
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === remote, error == nil else { return }
        if identified && identify && service.uuid.uuidString.count > 4 {
            // Only check which capabilities the app sees. Do not read,
            // write or subscribe to any vendor characteristic.
            let fields = service.characteristics ?? []
            let push: CBCharacteristicProperties = [.notify, .indicate, .notifyEncryptionRequired, .indicateEncryptionRequired]
            let updates = fields.filter { !$0.properties.intersection(push).isEmpty }
            let readable = fields.filter { $0.properties.contains(.read) }
            onEvent("Fields \(fields.count) · readable \(readable.count) · incoming updates \(updates.count)")
            return
        }
        guard service.uuid == info, !identified else { return }
        let fields = (service.characteristics ?? []).filter {
            ($0.uuid == model || $0.uuid == product) && $0.properties.contains(.read)
        }
        onEvent("Readable model and product fields · \(fields.count)")
        for field in fields { peripheral.readValue(for: field) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor field: CBCharacteristic, error: Error?) {
        guard peripheral === remote, !identified, error == nil, let value = field.value else { return }
        if field.uuid == model {
            let name = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
            identified = ["A2854", "A2540", "ATVRemote1,4", "Siri Remote", "Apple TV Remote"].contains(name)
        } else if field.uuid == product {
            // Bluetooth SIG PnP ID: Bluetooth vendor (Apple), product 0x0315.
            identified = value.starts(with: [0x01, 0x4C, 0x00, 0x15, 0x03])
        }
        if identified {
            onEvent("Product matches Siri Remote")
            peripheral.discoverServices(nil)
        } else {
            onEvent("Product field did not identify a Siri Remote")
        }
    }

    func stop() {
        ready = nil
        if let remote {
            remote.delegate = nil
            central?.cancelPeripheralConnection(remote)
        }
        remote = nil
        identified = false
        central?.delegate = nil
        central = nil
        lastResult = ""
    }
}
