import Foundation
import IOBluetooth

/// All transport callbacks and state updates live on the main run loop.
public final class BudsController: NSObject, IOBluetoothRFCOMMChannelDelegate {
    public private(set) var status = "Looking for your buds…" { didSet { if status != oldValue { notify() } } }
    public private(set) var connected = false { didSet { if connected != oldValue { notify() } } }
    public private(set) var bluetoothConnected = false { didSet { if bluetoothConnected != oldValue { notify() } } }
    public private(set) var controlConnectionTimedOut = false { didSet { if controlConnectionTimedOut != oldValue { notify() } } }
    public private(set) var noise: NoiseSetting? { didSet { if noise != oldValue { notify() } } }
    public private(set) var left: Battery? { didSet { if left != oldValue { notify() } } }
    public private(set) var right: Battery? { didSet { if right != oldValue { notify() } } }
    public private(set) var caseBattery: Battery? { didSet { if caseBattery != oldValue { notify() } } }
    public private(set) var firmware = "" { didSet { if firmware != oldValue { notify() } } }
    public private(set) var peerFirmware: String? { didSet { if peerFirmware != oldValue { notify() } } }
    public private(set) var productID: UInt16? { didSet { if productID != oldValue { notify() } } }
    public private(set) var changing = false { didSet { if changing != oldValue { notify() } } }
    public private(set) var updatingFirmware = false { didSet { if updatingFirmware != oldValue { notify() } } }
    public private(set) var earbudSettings: EarbudSettings? { didSet { if earbudSettings != oldValue { notify() } } }
    public private(set) var model: EarbudModel = .redmiBuds8Pro { didSet { if model != oldValue { notify() } } }
    public private(set) var availableModels: [EarbudModel] = [] { didSet { if availableModels != oldValue { notify() } } }
    public private(set) var huaweiSettings = HuaweiSettings() { didSet { if huaweiSettings != oldValue { notify() } } }
    public private(set) var lastError: String? { didSet { if lastError != oldValue { notify() } } }
    public var log: ((String) -> Void)?
    public var onNoise: ((NoiseSetting) -> Void)?
    public var onCommandComplete: ((Bool) -> Void)?

    private var observers: [UUID: () -> Void] = [:]
    private var suppressNotifications = false
    private var pendingNotification = false

    @discardableResult
    public func addObserver(_ handler: @escaping () -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    public func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    private func notify() {
        if suppressNotifications {
            pendingNotification = true
            return
        }
        for handler in observers.values {
            handler()
        }
    }

    private func batch(_ updates: () -> Void) {
        let wasSuppressed = suppressNotifications
        suppressNotifications = true
        updates()
        suppressNotifications = wasSuppressed
        if !wasSuppressed && pendingNotification {
            pendingNotification = false
            notify()
        }
    }

    private var device: IOBluetoothDevice?
    private var channel: IOBluetoothRFCOMMChannel?
    private var decoder = PacketDecoder()
    private var huaweiDecoder = HuaweiDecoder()
    private var huaweiVerified = false
    private var huaweiBusy = false
    private var huaweiSession = UUID()
    private var huaweiPending: (id: UUID, feature: HuaweiFeature, completion: (HuaweiPacket?) -> Void)?
    private var sequence: UInt8 = 0
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [ObjectIdentifier: IOBluetoothUserNotification] = [:]
    private var activeRefreshTimer: Timer?
    private var connectingWatchTimer: Timer?
    private var retryTimer: Timer?
    private var retryCount = 0
    private var activeMonitoring = false
    private var timeout: Timer?
    private var queryTimeout: Timer?
    private var idleTimeout: Timer?
    private var connecting = false
    private var ancStrength: UInt8 = 19 // Initial value verified on this model; updated from actual reads.
    private var transparencyStrength: UInt8 = 0
    private var stopped = false
    private var queue: [(opcode: UInt8, payload: [UInt8], timeout: TimeInterval, completion: (Packet?) -> Void)] = []
    private var pending: (opcode: UInt8, sequence: UInt8, completion: (Packet?) -> Void)?
    private var connectionWaiters: [CheckedContinuation<Void, Error>] = []
    private var frames = MMAFrameQueue()
    private var writingChunk: NSMutableData?
    private var firmwareTargetAddress: String?
    private let pairedDevices: () -> [IOBluetoothDevice]
    private let useSystemNotifications: Bool

    public override convenience init() {
        self.init(
            pairedDevices: { IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [] },
            useSystemNotifications: true
        )
    }
    init(pairedDevices: @escaping () -> [IOBluetoothDevice], useSystemNotifications: Bool = false) {
        self.pairedDevices = pairedDevices
        self.useSystemNotifications = useSystemNotifications
        super.init()
    }

    /// Creates an isolated controller with zero Bluetooth hardware queries or system notifications.
    public static func makeForTesting() -> BudsController {
        BudsController(pairedDevices: { [] }, useSystemNotifications: false)
    }

    /// Injects deterministic connection, battery, noise, and model state for headless UI tests.
    public func applyMockStateForTesting(
        model: EarbudModel,
        availableModels: [EarbudModel] = [],
        connected: Bool,
        status: String,
        noise: NoiseSetting? = nil,
        left: Battery? = nil,
        right: Battery? = nil,
        caseBattery: Battery? = nil,
        firmware: String = "",
        lastError: String? = nil
    ) {
        batch {
            self.model = model
            self.availableModels = availableModels
            self.connected = connected
            self.bluetoothConnected = connected
            self.status = status
            self.noise = noise
            self.left = left
            self.right = right
            self.caseBattery = caseBattery
            self.firmware = firmware
            self.lastError = lastError
        }
    }

    /// Enables or disables periodic 30-second state refreshes. Only enable while a controls
    /// popover or window is actually visible so idle mode incurs zero timers or RFCOMM wakeups.
    public func setActiveMonitoring(_ active: Bool) {
        guard activeMonitoring != active else { return }
        activeMonitoring = active
        updateActiveRefreshTimer()
    }

    public func start() {
        stopped = false
        retryCount = 0
        retryTimer?.invalidate(); retryTimer = nil
        if useSystemNotifications, connectNotification == nil {
            connectNotification = IOBluetoothDevice.register(
                forConnectNotifications: self,
                selector: #selector(handleBluetoothConnect(_:device:))
            )
        }
        connect()
    }
    public func stop() {
        guard !updatingFirmware else { return }
        stopped = true
        activeMonitoring = false
        connectNotification?.unregister(); connectNotification = nil
        for note in disconnectNotifications.values { note.unregister() }
        disconnectNotifications.removeAll()
        activeRefreshTimer?.invalidate(); activeRefreshTimer = nil
        connectingWatchTimer?.invalidate(); connectingWatchTimer = nil
        retryTimer?.invalidate(); retryTimer = nil
        batch {
            disconnect("Disconnected")
            bluetoothConnected = false
            availableModels = []
        }
    }
    public func reconnect() {
        guard !updatingFirmware else { return }
        // Closing an opening channel does not reliably cancel it in bluetoothd.
        // Keep its delegate so a late success can finish the original attempt.
        if connecting, channel != nil, device?.isConnected() == true { return }
        retryCount = 0
        retryTimer?.invalidate(); retryTimer = nil
        disconnect("Reconnecting…")
        stopped = false
        connect()
    }

    @objc private func handleBluetoothConnect(_ notification: IOBluetoothUserNotification, device connectedDevice: IOBluetoothDevice) {
        guard !stopped, matchesBuds(connectedDevice) else { return }
        log?("Bluetooth connected: \(connectedDevice.name ?? connectedDevice.addressString ?? "earbuds")")
        trackDisconnect(for: connectedDevice)
        retryCount = 0
        retryTimer?.invalidate(); retryTimer = nil
        updateBluetoothConnection()
        guard !updatingFirmware, !connecting, !connected else { return }
        connect()
    }

    @objc private func handleBluetoothDisconnect(_ notification: IOBluetoothUserNotification, device disconnectedDevice: IOBluetoothDevice) {
        let key = ObjectIdentifier(disconnectedDevice)
        disconnectNotifications.removeValue(forKey: key)?.unregister()
        guard !stopped else { return }
        log?("Bluetooth disconnected: \(disconnectedDevice.name ?? disconnectedDevice.addressString ?? "earbuds")")
        let nextDevice = updateBluetoothConnection()
        guard !updatingFirmware else { return }
        if disconnectedDevice == device || device?.isConnected() != true {
            retryTimer?.invalidate(); retryTimer = nil
            disconnect("Buds disconnected")
            if nextDevice != nil {
                connect()
            }
        }
    }

    private func trackDisconnect(for btDevice: IOBluetoothDevice) {
        guard useSystemNotifications else { return }
        let key = ObjectIdentifier(btDevice)
        guard disconnectNotifications[key] == nil else { return }
        if let note = btDevice.register(
            forDisconnectNotification: self,
            selector: #selector(handleBluetoothDisconnect(_:device:))
        ) {
            disconnectNotifications[key] = note
        }
    }

    private func updateActiveRefreshTimer() {
        activeRefreshTimer?.invalidate()
        activeRefreshTimer = nil
        guard activeMonitoring, connected, !stopped, !updatingFirmware else { return }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, self.activeMonitoring, self.connected, !self.updatingFirmware else { return }
            self.refresh()
        }
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        activeRefreshTimer = timer
    }

    private func updateConnectingWatchTimer() {
        connectingWatchTimer?.invalidate()
        connectingWatchTimer = nil
        guard !stopped, connecting || controlConnectionTimedOut else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.updateBluetoothConnection()
            guard !self.updatingFirmware else { return }
            if (self.connected || self.connecting || self.controlConnectionTimedOut), self.device?.isConnected() != true {
                self.disconnect("Buds disconnected")
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        connectingWatchTimer = timer
    }

    private func scheduleRetryIfBluetoothConnected() {
        retryTimer?.invalidate()
        retryTimer = nil
        guard !stopped, !updatingFirmware, !connecting, !connected, !controlConnectionTimedOut else { return }
        guard bluetoothConnected, retryCount < 5 else { return }
        let delays: [TimeInterval] = [6, 12, 20, 30, 30]
        let delay = delays[min(retryCount, delays.count - 1)]
        retryCount += 1
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.retryTimer = nil
            guard !self.stopped, !self.updatingFirmware, !self.connecting, !self.connected else { return }
            self.connect()
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }

    private func deviceModel(_ device: IOBluetoothDevice) -> EarbudModel? {
        InstanceControl.deviceModel(device)
    }
    private func matchesBuds(_ device: IOBluetoothDevice) -> Bool { deviceModel(device) != nil }
    @discardableResult
    private func updateBluetoothConnection() -> IOBluetoothDevice? {
        let devices = pairedDevices().filter {
            matchesBuds($0) && $0.isConnected()
        }
        for btDevice in devices { trackDisconnect(for: btDevice) }
        let models = EarbudModel.allCases.filter { candidate in devices.contains { deviceModel($0) == candidate } }
        let buds: IOBluetoothDevice?
        if updatingFirmware {
            // Pin firmware reconnects to the exact Redmi device being updated so a
            // concurrently connected Huawei headset can never hijack OTA verification.
            buds = devices.first(where: {
                deviceModel($0) == .redmiBuds8Pro
                    && (firmwareTargetAddress == nil || $0.addressString == firmwareTargetAddress)
            })
        } else {
            let preferred = UserDefaults.standard.string(forKey: "preferredEarbudModel").flatMap(EarbudModel.init(rawValue:))
            buds = devices.first(where: { deviceModel($0) == (preferred ?? model) }) ?? devices.first
        }
        batch {
            if availableModels != models { availableModels = models }
            if bluetoothConnected != (buds != nil) { bluetoothConnected = buds != nil }
        }
        return buds
    }
    private func connect() {
        guard !stopped, !connecting, channel == nil else { return }
        guard let buds = updateBluetoothConnection() else {
            if connected { disconnect("Buds disconnected") }
            status = "Connect your Redmi or Huawei buds in Bluetooth settings"
            return
        }
        retryTimer?.invalidate(); retryTimer = nil
        batch {
            model = deviceModel(buds) ?? .redmiBuds8Pro
            device = buds
            connecting = true
            lastError = nil
            status = "Connecting to your buds…"
        }
        updateConnectingWatchTimer()
        let result = buds.performSDPQuery(self)
        if result != kIOReturnSuccess {
            disconnect("Service discovery failed (\(result))")
            scheduleRetryIfBluetoothConnected()
            return
        }
        queryTimeout = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.channel == nil {
                self.disconnect("Bluetooth service discovery timed out")
                self.scheduleRetryIfBluetoothConnected()
                return
            }
            // A timeout is not an RFCOMM open-completion event. Discarding the
            // channel here can leave an orphaned DLCI and make every retry fail.
            // Keep it until a callback or physical disconnect; a force-close
            // after another grace period cannot safely clear that daemon state.
            self.queryTimeout = nil
            self.batch {
                self.controlConnectionTimedOut = true
                self.connected = false
                self.status = "Waiting for earbud controls"
                self.lastError = "If controls stay unavailable, restart your earbuds using their charging case, then reconnect them to this Mac."
            }
            self.updateActiveRefreshTimer()
            self.updateConnectingWatchTimer()
            self.log?("Control channel opening timed out; retaining pending channel until completion or Bluetooth disconnect")
            self.failRequests("The earbuds' control connection timed out. Restart the earbuds and reconnect.")
        }
    }
    @objc public func sdpQueryComplete(_ queriedDevice: IOBluetoothDevice!, status result: IOReturn) {
        guard connecting, !stopped, queriedDevice == device, channel == nil else { return }
        guard result == kIOReturnSuccess else {
            disconnect("Service discovery failed (\(result))")
            scheduleRetryIfBluetoothConnected()
            return
        }
        // Resolve this model's advertised service and RFCOMM channel through SDP.
        let uuidBytes = model.serviceUUID
        let uuid = uuidBytes.withUnsafeBytes { IOBluetoothSDPUUID(bytes: $0.baseAddress, length: $0.count) }
        guard let service = queriedDevice.getServiceRecord(for: uuid) else {
            disconnect("Earbud control service unavailable")
            scheduleRetryIfBluetoothConnected()
            return
        }
        var channelID: BluetoothRFCOMMChannelID = 0
        guard service.getRFCOMMChannelID(&channelID) == kIOReturnSuccess, channelID > 0 else {
            disconnect("Earbud control channel unavailable")
            scheduleRetryIfBluetoothConnected()
            return
        }
        log?("Opening \(model.title) RFCOMM channel \(channelID)")
        let result = queriedDevice.openRFCOMMChannelAsync(&channel, withChannelID: channelID, delegate: self)
        if result != kIOReturnSuccess {
            disconnect("Could not open control channel (\(result))")
            scheduleRetryIfBluetoothConnected()
        }
    }
    public func rfcommChannelOpenComplete(_ openedChannel: IOBluetoothRFCOMMChannel!, status result: IOReturn) {
        guard let openedChannel else { return }
        guard openedChannel == channel else { openedChannel.close(); return }
        // An extra completion for the current, already-open channel must not close it.
        guard !stopped, connecting else { return }
        queryTimeout?.invalidate(); queryTimeout = nil
        guard result == kIOReturnSuccess else {
            disconnect("Control connection failed (\(result))")
            scheduleRetryIfBluetoothConnected()
            return
        }
        retryCount = 0
        retryTimer?.invalidate(); retryTimer = nil
        batch {
            connecting = false
            controlConnectionTimedOut = false
            lastError = nil
            connected = true
            status = "Reading your buds…"
        }
        updateConnectingWatchTimer()
        updateActiveRefreshTimer()
        let waiters = connectionWaiters; connectionWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if queue.isEmpty { if !updatingFirmware { refresh() } }
        else { processQueue() }
    }
    public func rfcommChannelClosed(_ closedChannel: IOBluetoothRFCOMMChannel!) {
        guard closedChannel == channel else { return }
        disconnect("Buds disconnected")
        // If only the RFCOMM control channel dropped while Bluetooth audio stayed connected,
        // schedule a bounded automatic recovery instead of leaving controls offline.
        if !stopped, !updatingFirmware, updateBluetoothConnection() != nil {
            scheduleRetryIfBluetoothConnected()
        }
    }
    private func disconnect(_ message: String) {
        queryTimeout?.invalidate(); queryTimeout = nil
        idleTimeout?.invalidate(); idleTimeout = nil
        timeout?.invalidate(); timeout = nil
        activeRefreshTimer?.invalidate(); activeRefreshTimer = nil
        connectingWatchTimer?.invalidate(); connectingWatchTimer = nil
        decoder = PacketDecoder()
        huaweiDecoder = HuaweiDecoder(); huaweiVerified = false
        huaweiSession = UUID(); huaweiBusy = false
        frames = MMAFrameQueue()
        let oldChannel = channel
        channel = nil
        oldChannel?.setDelegate(nil)
        oldChannel?.close()
        writingChunk = nil
        batch {
            connecting = false
            connected = false
            controlConnectionTimedOut = false
            huaweiSettings = HuaweiSettings()
            earbudSettings = nil
            noise = nil; left = nil; right = nil; caseBattery = nil
            firmware = ""; peerFirmware = nil; productID = nil
            status = message
        }
        log?(message)
        failRequests(message)
    }
    private func failRequests(_ message: String) {
        let failedHuawei = huaweiPending; huaweiPending = nil
        failedHuawei?.completion(nil)
        let failedPending = pending; pending = nil
        let failedQueue = queue; queue.removeAll()
        let failedConnections = connectionWaiters; connectionWaiters.removeAll()
        failedConnections.forEach { $0.resume(throwing: FirmwareFailure(message)) }
        failedPending?.completion(nil)
        failedQueue.forEach { $0.completion(nil) }
        if changing { finishChange(false, error: message) }
    }
    private func send(_ bytes: [UInt8]) -> Bool {
        guard let channel, channel.isOpen() else { return false }
        if updatingFirmware { log?("TX firmware frame: opcode=\(String(format: "%02X", bytes[4])) bytes=\(bytes.count) mtu=\(channel.getMTU())") }
        else { log?("TX " + bytes.map { String(format: "%02x", $0) }.joined(separator: " ")) }
        frames.append(bytes)
        return drainWrites()
    }
    private func drainWrites() -> Bool {
        guard writingChunk == nil else { return true }
        guard let channel, channel.isOpen(), channel.getMTU() > 0 else { return false }
        guard let bytes = frames.nextChunk(maximum: Int(channel.getMTU())) else { return true }
        let chunk = NSMutableData(data: Data(bytes))
        writingChunk = chunk // Keep the asynchronous write buffer alive through its callback.
        let result = channel.writeAsync(chunk.mutableBytes, length: UInt16(chunk.length), refcon: nil)
        if result != kIOReturnSuccess {
            writingChunk = nil
            frames.completed(success: false)
        }
        return result == kIOReturnSuccess
    }
    public func rfcommChannelWriteComplete(_ sender: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status result: IOReturn) {
        guard sender == channel, writingChunk != nil else { return }
        writingChunk = nil
        frames.completed(success: result == kIOReturnSuccess)
        if result != kIOReturnSuccess || !drainWrites() { disconnect("Bluetooth write failed (\(result))") }
    }
    private func request(_ opcode: UInt8, _ payload: [UInt8], timeout: TimeInterval = 3, completion: @escaping (Packet?) -> Void) {
        guard connected else { completion(nil); return }
        queue.append((opcode, payload, timeout, completion))
        processQueue()
    }
    private func processQueue() {
        guard pending == nil, connected else { return }
        if queue.isEmpty {
            guard !changing, !updatingFirmware, channel != nil else { return }
            idleTimeout?.invalidate()
            idleTimeout = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                guard let self, self.pending == nil, self.queue.isEmpty, !self.changing, !self.updatingFirmware else { return }
                let idleChannel = self.channel
                self.channel = nil
                self.decoder = PacketDecoder()
                self.frames = MMAFrameQueue()
                idleChannel?.setDelegate(nil)
                idleChannel?.close()
                self.writingChunk = nil
                self.log?("Released idle control channel; audio remains connected")
            }
            return
        }
        idleTimeout?.invalidate(); idleTimeout = nil
        guard let channel, channel.isOpen() else { connect(); return }
        let item = queue.removeFirst()
        sequence &+= 1
        pending = (item.opcode, sequence, item.completion)
        timeout = Timer.scheduledTimer(withTimeInterval: item.timeout, repeats: false) { [weak self] _ in
            guard let self, let pending = self.pending else { return }
            self.pending = nil; self.timeout = nil
            self.log?("Request timed out: \(pending.opcode)")
            pending.completion(nil)
            self.processQueue()
        }
        if !send(Packet.encode(opcode: item.opcode, sequence: sequence, payload: item.payload)) {
            disconnect("Bluetooth write failed")
        }
    }
    public func rfcommChannelData(_ sender: IOBluetoothRFCOMMChannel!, data pointer: UnsafeMutableRawPointer!, length: Int) {
        guard sender == channel, let pointer, length > 0 else { return }
        let bytes = Array(UnsafeBufferPointer(start: pointer.assumingMemoryBound(to: UInt8.self), count: length))
        if !updatingFirmware { log?("RX " + bytes.map { String(format: "%02x", $0) }.joined(separator: " ")) }
        if model == .huaweiFreeBudsSE4ANC {
            for packet in huaweiDecoder.feed(bytes) {
                receiveHuawei(packet)
                if let pending = huaweiPending, pending.feature.accepts(packet) {
                    huaweiPending = nil; timeout?.invalidate(); timeout = nil
                    pending.completion(packet)
                }
            }
            return
        }
        for packet in decoder.feed(bytes) {
            if updatingFirmware { log?("RX firmware reply: opcode=\(String(format: "%02X", packet.opcode)) status=\(packet.status.map(String.init) ?? "request") bytes=\(packet.payload.count)") }
            if packet.isRequest {
                if packet.needsReply {
                    if !send(Packet.encode(opcode: packet.opcode, sequence: packet.sequence, payload: [], response: true)) {
                        disconnect("Bluetooth acknowledgment failed")
                        return
                    }
                }
                // Broadcasts can be retransmitted after a later change. Query authoritative state.
                if packet.opcode == 0xf4 || packet.opcode == 0x0e {
                    if !changing && !updatingFirmware && pending == nil && queue.isEmpty { refreshNoise() }
                }
                continue
            }
            guard let pending, packet.sequence == pending.sequence, packet.opcode == pending.opcode else { continue }
            self.pending = nil
            timeout?.invalidate(); timeout = nil
            pending.completion(packet.status == 0 ? packet : nil)
            processQueue()
        }
    }
    public func refresh() {
        if model == .huaweiFreeBudsSE4ANC { refreshHuawei(); return }
        guard connected, !connecting, !changing, !updatingFirmware, pending == nil, queue.isEmpty else { return }
        request(0x02, [0xff,0xff,0xff,0xff]) { [weak self] packet in
            guard let self, let packet else { return }
            for item in parseTLVs(packet.payload, idWidth: 1) {
                if item.id == 7, item.value.count == 3 {
                    self.left = Battery(item.value[0]); self.right = Battery(item.value[1]); self.caseBattery = Battery(item.value[2])
                } else if item.id == 1, item.value.count >= 2 {
                    let a = item.value[0], b = item.value[1]
                    self.firmware = "\(a >> 4).\(a & 15).\(b >> 4).\(b & 15)"
                    self.peerFirmware = item.value.count >= 4 ? MMAFirmwareImage.versionName(UInt16(item.value[2]) << 8 | UInt16(item.value[3])) : nil
                } else if item.id == 3, item.value.count == 4 {
                    self.productID = UInt16(item.value[2]) << 8 | UInt16(item.value[3])
                    if item.value == [0x27, 0x17, 0x50, 0xe3], let address = self.device?.addressString {
                        UserDefaults.standard.set(address, forKey: "verifiedBudsAddress")
                    }
                }
            }
        }
        refreshNoise()
    }
    private func refreshNoise(completion: ((NoiseSetting?) -> Void)? = nil) {
        request(0xf3, [0x00,0x0b]) { [weak self] packet in
            guard let self else { return }
            let setting = packet.flatMap { parseNoise($0.payload) }
            if let setting {
                self.noise = setting
                if setting.mode == .anc { self.ancStrength = setting.strength }
                if setting.mode == .transparency { self.transparencyStrength = setting.strength }
                self.status = "Connected"
                self.onNoise?(setting)
            } else if !self.changing {
                self.noise = nil
                self.lastError = "Could not read noise control. Try reconnecting."
                self.status = "Noise control unavailable"
            }
            completion?(setting)
        }
    }

    @MainActor private func ensureControlConnection() async throws {
        if connected, channel?.isOpen() == true { return }
        guard !stopped else { throw FirmwareFailure("Open the earbuds controls before changing settings.") }
        guard !controlConnectionTimedOut else {
            throw FirmwareFailure("The earbuds' control connection is still pending. Restart your earbuds using their charging case, then reconnect them to this Mac.")
        }
        if updateBluetoothConnection() == nil {
            guard let paired = pairedDevices().first(where: {
                matchesBuds($0)
            }), paired.openConnection() == kIOReturnSuccess else {
                throw FirmwareFailure("Connect REDMI Buds 8 Pro to this Mac in Bluetooth settings.")
            }
        }
        guard updateBluetoothConnection() != nil else {
            throw FirmwareFailure("The earbuds have not connected to this Mac yet. Try again once Bluetooth settings shows Connected.")
        }
        try await withCheckedThrowingContinuation { continuation in
            connectionWaiters.append(continuation)
            connect()
        }
    }

    @MainActor private func controlRequest(_ opcode: UInt8, _ payload: [UInt8], timeout: TimeInterval = 4) async throws -> Packet {
        guard connected, channel?.isOpen() == true else { throw FirmwareFailure("The earbuds' control connection is unavailable.") }
        return try await withCheckedThrowingContinuation { continuation in
            request(opcode, payload, timeout: timeout) { packet in
                if let packet { continuation.resume(returning: packet) }
                else { continuation.resume(throwing: FirmwareFailure("The earbuds did not complete control command \(String(format: "%02X", opcode)).")) }
            }
        }
    }

    @MainActor public func readEarbudSettings() async throws {
        try await settingsOperation(nil, action: nil)
    }
    @MainActor public func editEarbudSetting(_ edit: EarbudEdit) async throws {
        try await settingsOperation(edit, action: nil)
    }
    @MainActor public func performEarbudAction(_ action: EarbudAction) async throws -> String {
        try await settingsOperation(nil, action: action)
        return earbudActionResult ?? "Done"
    }
    public private(set) var earbudActionResult: String? { didSet { if earbudActionResult != oldValue { notify() } } }
    @MainActor private func settingsOperation(_ edit: EarbudEdit?, action: EarbudAction?) async throws {
        guard model == .redmiBuds8Pro else { throw FirmwareFailure("Use the Huawei settings for these earbuds.") }
        guard !changing, !updatingFirmware else { throw FirmwareFailure("Wait for the current earbud operation to finish.") }
        changing = true; lastError = nil
        idleTimeout?.invalidate(); idleTimeout = nil
        defer { changing = false; processQueue() }
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while pending != nil || !queue.isEmpty {
                guard ContinuousClock.now < deadline else { throw FirmwareFailure("The earbuds' controls are busy. Try again.") }
                try await Task.sleep(for: .milliseconds(100))
            }
            try await ensureControlConnection()
            try await readFirmwareVersions() // Confirm this model before offering its gesture actions.
            if let action {
                earbudActionResult = nil
                switch action {
                case .fitTest:
                    _ = try await controlRequest(0xf2, [3, 0, 5, 1])
                    try await Task.sleep(for: .seconds(5))
                    for _ in 0..<10 {
                        if let result = EarTipFit.results(try await controlRequest(0xf3, [0, 6]).payload) { earbudActionResult = result; return }
                        try await Task.sleep(for: .seconds(1))
                    }
                    throw FirmwareFailure("The fit test did not return a result. Wear both earbuds and try again.")
                case let .find(side):
                    guard [UInt8(1), 2, 3].contains(side), EarTipFit.mayFind(try await controlRequest(0xf3, [0, 12]).payload) else {
                        throw FirmwareFailure("Take both earbuds out of your ears before playing the find sound.")
                    }
                    _ = try await controlRequest(0xf2, [4, 0, 9, 1, side])
                    earbudActionResult = "Find sound requested. Tap Stop sound when you have found your earbuds."
                case .stopFinding:
                    _ = try await controlRequest(0xf2, [4, 0, 9, 0, 3])
                    earbudActionResult = "Stop sound acknowledged."
                }
                return
            }
            let before = try await queryEarbudSettings()
            earbudSettings = before
            if let edit {
                let change = try before.change(edit)
                try Task.checkCancellation()
                _ = try await controlRequest(change.opcode, change.payload)
                let actual = try await queryEarbudSettings()
                earbudSettings = actual
                guard actual.confirms(change) else { throw FirmwareFailure("The earbuds did not confirm the setting change. Their current settings are shown.") }
                log?("Earbud setting verified: config=\(change.id)")
            }
        } catch { lastError = error.localizedDescription; throw error }
    }

    @MainActor private func queryEarbudSettings() async throws -> EarbudSettings {
        var payload: [UInt8] = []
        for offset in stride(from: 0, to: EarbudSettings.query.count, by: 2) {
            let query = Array(EarbudSettings.query[offset..<offset + 2])
            payload += try await controlRequest(0xf3, query).payload
            log?("Read earbud config \(query[1])")
        }
        return try EarbudSettings(payload: payload, runInfo: try await controlRequest(0x09, EarbudSettings.wearQuery).payload)
    }
    @MainActor private func beginFirmwareOperation() async throws {
        guard model == .redmiBuds8Pro else { throw FirmwareFailure("Huawei firmware installation is not supported. Use Huawei Audio Connect to update these earbuds.") }
        guard !updatingFirmware, !changing else { throw FirmwareFailure("Wait for the current earbud operation to finish.") }
        updatingFirmware = true
        firmwareTargetAddress = device?.addressString
        idleTimeout?.invalidate(); idleTimeout = nil
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while pending != nil || !queue.isEmpty {
                guard ContinuousClock.now < deadline else { throw FirmwareFailure("The earbuds' controls are busy. Try again.") }
                try await Task.sleep(for: .milliseconds(100))
            }
            try await ensureControlConnection()
            if firmwareTargetAddress == nil { firmwareTargetAddress = device?.addressString }
        } catch { endFirmwareOperation(); throw error }
    }
    private func endFirmwareOperation() {
        updatingFirmware = false
        firmwareTargetAddress = nil
        updateActiveRefreshTimer()
        if connected, noise == nil { refresh() }
        else { processQueue() }
    }

    @MainActor private func readFirmwareVersions() async throws {
        let fields = parseTLVs(try await controlRequest(0x02, [0xff, 0xff, 0xff, 0xff]).payload, idWidth: 1)
        guard fields.first(where: { $0.id == 3 })?.value == [0x27, 0x17, 0x50, 0xe3],
              let versions = fields.first(where: { $0.id == 1 })?.value, versions.count == 4 else {
            throw FirmwareFailure("These settings require the Chinese REDMI Buds 8 Pro model (2717/50E3), with both earbuds connected.")
        }
        productID = 0x50e3
        if let address = device?.addressString { UserDefaults.standard.set(address, forKey: "verifiedBudsAddress") }
        firmware = MMAFirmwareImage.versionName(UInt16(versions[0]) << 8 | UInt16(versions[1]))
        peerFirmware = MMAFirmwareImage.versionName(UInt16(versions[2]) << 8 | UInt16(versions[3]))
        if let batteries = fields.first(where: { $0.id == 7 })?.value, batteries.count == 3 {
            left = Battery(batteries[0]); right = Battery(batteries[1]); caseBattery = Battery(batteries[2])
        }
        log?("Firmware readback: primary=\(firmware) peer=\(peerFirmware ?? "unavailable")")
    }

    @MainActor public func checkFirmwareVersions() async throws {
        try await beginFirmwareOperation()
        defer { endFirmwareOperation() }
        try await readFirmwareVersions()
    }
    @MainActor private func firmwareEligibility(_ image: MMAFirmwareImage) async throws {
        try await readFirmwareVersions()
        guard let current = MMAFirmwareImage.versionCode(firmware), current >> 12 == image.version >> 12, current <= image.version,
              let peer = peerFirmware.flatMap(MMAFirmwareImage.versionCode), peer >> 12 == image.version >> 12, peer <= image.version else {
            throw FirmwareFailure("The firmware does not match both earbuds' hardware and software versions.")
        }
        let identifier = try await controlRequest(0xe1, []).payload
        guard identifier == [0, 0, 0, 0, 0, 14] else { throw FirmwareFailure("This model's firmware identification layout is not supported.") }
        let reply = try await controlRequest(0xe2, image.identification).payload
        guard reply.count == 1 else { throw FirmwareFailure("The earbuds returned an invalid update-readiness response.") }
        log?("Firmware eligibility: result=\(reply[0]) target=\(image.versionName)")
        if let problem = FirmwareFailure.eligibility(reply[0]) { throw FirmwareFailure(problem) }
    }
    @MainActor public func checkFirmwareReadiness(_ image: MMAFirmwareImage) async throws {
        try await beginFirmwareOperation()
        defer { endFirmwareOperation() }
        try await firmwareEligibility(image)
    }

    /// Installation is invoked only by the Mac app's explicit Update earbuds action.
    @MainActor public func installFirmware(_ image: MMAFirmwareImage, progress: (Double, String) -> Void) async throws {
        try await beginFirmwareOperation()
        defer { endFirmwareOperation() }
        var entered = false
        do {
            try await firmwareEligibility(image)
            try Task.checkCancellation()
            progress(0, "Preparing the earbuds…")
            entered = true
            var block = try MMAUpdateBlock(response: try await controlRequest(0xe3, [], timeout: 30).payload, entering: true)
            let withCRC = block.requiresCRC
            var previousOffset = -1
            while !block.finished {
                try Task.checkCancellation()
                guard block.offset > previousOffset else { throw FirmwareFailure("The firmware transfer stopped making progress.") }
                let payload = try image.block(offset: block.offset, length: block.length, withCRC: withCRC)
                if block.delayMilliseconds > 0 { try await Task.sleep(for: .milliseconds(block.delayMilliseconds)) }
                progress(Double(block.offset) / Double(image.bytes.count), "Updating. Keep both earbuds in the open case.")
                log?("Firmware block: offset=\(block.offset) length=\(block.length)")
                previousOffset = block.offset
                block = try MMAUpdateBlock(response: try await controlRequest(0xe5, payload, timeout: 12).payload, entering: false)
            }
            try Task.checkCancellation()
            if block.delayMilliseconds > 0 { try await Task.sleep(for: .milliseconds(block.delayMilliseconds)) }
            progress(1, "Verifying the firmware…")
            guard try await controlRequest(0xe6, [], timeout: 30).payload == [0] else {
                throw FirmwareFailure("The earbuds did not verify the firmware.")
            }
            entered = false
            log?("Firmware transfer verified: \(image.versionName)")
            progress(1, "Restarting and checking both earbuds…")
            do { _ = try await controlRequest(0x03, [0], timeout: 5) }
            catch { log?("Firmware reboot acknowledgment: \(error.localizedDescription)") }
            let deadline = ContinuousClock.now.advanced(by: .seconds(120))
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .seconds(5))
                do {
                    try await ensureControlConnection()
                    try await readFirmwareVersions()
                    if firmware == image.versionName, peerFirmware == image.versionName {
                        log?("Firmware update complete: both earbuds \(image.versionName)")
                        lastError = nil; status = "Connected"
                        return
                    }
                } catch { log?("Waiting for updated earbuds: \(error.localizedDescription)") }
            }
            throw FirmwareFailure("Firmware transfer was verified, but both new versions could not be confirmed yet. Reconnect and check the versions before trying another update.")
        } catch {
            if entered, connected, channel?.isOpen() == true {
                do { log?("Firmware exit confirmed: \(try await controlRequest(0xe4, [], timeout: 8).payload == [0])") }
                catch { log?("Could not confirm firmware exit: \(error.localizedDescription)") }
            }
            lastError = error.localizedDescription
            log?("Firmware operation ended: \(error.localizedDescription)")
            throw error
        }
    }
    public func setMode(_ mode: NoiseMode) {
        setNoise(NoiseSetting(mode: mode, strength: mode == .anc ? ancStrength : mode == .transparency ? transparencyStrength : 0))
    }
    public func setStrength(_ strength: UInt8, for mode: NoiseMode) {
        if model == .huaweiFreeBudsSE4ANC {
            guard mode == .anc, noise?.mode == .anc, HuaweiSettings.ancLevels.contains(where: { $0.id == strength }) else { return }
            setHuaweiNoise(mode: mode, level: strength); return
        }
        guard noise?.mode == mode, let range = mode.strengthRange, range.contains(strength) else { return }
        setNoise(NoiseSetting(mode: mode, strength: strength), manualANC: mode == .anc)
    }
    public func setNoise(_ setting: NoiseSetting, manualANC: Bool = false) {
        if model == .huaweiFreeBudsSE4ANC { setHuaweiNoise(mode: setting.mode, level: manualANC ? setting.strength : nil); return }
        guard connected, !connecting, noise != nil, !changing, !updatingFirmware else { return }
        changing = true; lastError = nil
        if manualANC {
            // Xiaomi's adaptive mode overrides manual strength. Read it before changing anything.
            request(0xf3, [0, 0x25]) { [weak self] response in
                guard let self else { return }
                guard let value = response.flatMap({ parseTLVs($0.payload, idWidth: 2).first { $0.id == 0x25 }?.value }),
                      value == [0] || value == [1] else {
                    self.finishChange(false, error: "Could not check smart ANC. Try again."); return
                }
                if value == [0] { self.writeNoise(setting); return }
                self.request(0xf2, [3, 0, 0x25, 0]) { [weak self] ack in
                    guard let self else { return }
                    guard ack != nil else { self.finishChange(false, error: "Could not turn off smart ANC."); return }
                    self.request(0xf3, [0, 0x25]) { [weak self] reply in
                        guard let self else { return }
                        guard reply.flatMap({ parseTLVs($0.payload, idWidth: 2).first { $0.id == 0x25 }?.value }) == [0] else {
                            self.finishChange(false, error: "Buds did not confirm manual ANC."); return
                        }
                        self.writeNoise(setting)
                    }
                }
            }
        } else { writeNoise(setting) }
    }
    private func writeNoise(_ setting: NoiseSetting) {
        request(0xf2, [0x04,0x00,0x0b,setting.mode.rawValue,setting.strength]) { [weak self] response in
            guard let self else { return }
            guard response != nil else { self.finishChange(false, error: "Buds did not acknowledge the change. Refresh and try again."); self.refreshNoise(); return }
            self.refreshNoise { [weak self] actual in
                guard let self else { return }
                self.finishChange(actual == setting, error: actual == setting ? nil : "Buds did not confirm the requested mode. Try again.")
            }
        }
    }
    private func finishChange(_ success: Bool, error: String?) {
        changing = false; lastError = error
        log?(success ? "Mode verified by readback" : error ?? "Change failed")
        onCommandComplete?(success)
    }

    public func selectModel(_ selected: EarbudModel) {
        guard !changing, !updatingFirmware, selected != model else { return }
        if connecting, channel != nil {
            lastError = "Wait for the pending control connection, or restart those earbuds before switching devices."
            return
        }
        UserDefaults.standard.set(selected.rawValue, forKey: "preferredEarbudModel")
        disconnect("Switching earbuds…")
        connect()
    }
    private func receiveHuawei(_ packet: HuaweiPacket) {
        if let feature = HuaweiFeature.allCases.first(where: { $0.accepts(packet) }) {
            huaweiSettings.packets[feature] = packet
            if feature == .info { firmware = packet.text(7) ?? "" }
            if feature == .anc, huaweiVerified, let setting = huaweiSettings.noise {
                noise = setting; status = "Connected"; onNoise?(setting)
            }
        } else if packet.command == 0x0127, packet.fields[2]?.count == 3 {
            huaweiSettings.packets[.battery] = HuaweiPacket(0x0108, packet.fields)
        } else if packet.command == 0x2b03, !huaweiBusy, !changing {
            refreshHuawei()
        }
        if let packet = huaweiSettings.packets[.battery], let levels = packet.fields[2], levels.count == 3 {
            let charge = packet.fields[3] ?? []
            func battery(_ index: Int) -> Battery? {
                Battery(percent: levels[index], charging: charge.indices.contains(index) && charge[index] == 1)
            }
            left = battery(0); right = battery(1); caseBattery = battery(2)
        }
    }
    @MainActor private func huaweiRead(_ feature: HuaweiFeature) async throws -> HuaweiPacket {
        guard connected, model == .huaweiFreeBudsSE4ANC, channel?.isOpen() == true, huaweiPending == nil else {
            throw FirmwareFailure("The Huawei control connection is busy or unavailable.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            let id = UUID()
            huaweiPending = (id, feature, { packet in
                if let packet { continuation.resume(returning: packet) }
                else { continuation.resume(throwing: FirmwareFailure("The earbuds did not return \(feature.title).")) }
            })
            scheduleHuaweiTimeout(id, feature: feature)
            if !send(feature.query.encoded()) { disconnect("Huawei Bluetooth write failed") }
        }
    }
    private func scheduleHuaweiTimeout(_ id: UUID, feature: HuaweiFeature) {
        timeout = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            guard let self, let pending = self.huaweiPending, pending.id == id else { return }
            self.huaweiPending = nil; self.timeout = nil
            self.huaweiSettings.packets.removeValue(forKey: feature)
            if feature == .anc { self.noise = nil }
            pending.completion(nil)
        }
    }
    @MainActor private func verifyHuawei() async throws {
        guard !huaweiVerified else { return }
        let info = try await huaweiRead(.info)
        guard info.text(15) == "BTFT0026" else {
            throw FirmwareFailure("This Huawei device did not identify as FreeBuds SE 4 ANC (BTFT0026). Controls are disabled.")
        }
        huaweiVerified = true
        if let address = device?.addressString { UserDefaults.standard.set(address, forKey: "verifiedHuaweiBudsAddress") }
        log?("Verified Huawei FreeBuds SE 4 ANC (BTFT0026), firmware \(firmware)")
    }
    private func refreshHuawei() {
        guard connected, !connecting, !changing, !huaweiBusy else { return }
        huaweiBusy = true
        let session = huaweiSession
        Task { @MainActor in
            defer { if self.huaweiSession == session { self.huaweiBusy = false } }
            do {
                try await self.verifyHuawei()
                _ = try await self.huaweiRead(.battery)
                _ = try await self.huaweiRead(.anc)
                self.lastError = nil
            } catch {
                guard self.huaweiSession == session else { return }
                self.lastError = error.localizedDescription; self.status = "Could not read Huawei controls"
            }
        }
    }
    @MainActor public func readHuaweiSettings() async throws {
        try await huaweiOperation {
            for feature in HuaweiFeature.allCases {
                do { _ = try await self.huaweiRead(feature) }
                catch {
                    if [.info, .battery, .anc].contains(feature) { throw error }
                    self.log?("Huawei optional setting unavailable: \(feature.rawValue)")
                }
            }
        }
    }
    @MainActor private func huaweiOperation(_ operation: () async throws -> Void) async throws {
        guard model == .huaweiFreeBudsSE4ANC, connected, !changing, !updatingFirmware else {
            throw FirmwareFailure("Connect your Huawei earbuds and wait for the current operation to finish.")
        }
        changing = true; lastError = nil
        let session = huaweiSession
        defer { if huaweiSession == session { changing = false } }
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while huaweiBusy {
                guard huaweiSession == session, ContinuousClock.now < deadline else { throw FirmwareFailure("Huawei controls are busy. Try again.") }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard huaweiSession == session else { throw FirmwareFailure("The earbuds disconnected.") }
            try await verifyHuawei()
            try Task.checkCancellation()
            try await operation()
        } catch {
            if huaweiSession == session { lastError = error.localizedDescription }
            throw error
        }
    }
    @MainActor private func huaweiChange(_ feature: HuaweiFeature, packet: HuaweiPacket, matches: (HuaweiPacket) -> Bool) async throws {
        guard huaweiVerified, packet.command == feature.writeCommand else { throw FirmwareFailure("Huawei model or command is unverified.") }
        try Task.checkCancellation()
        guard send(packet.encoded()) else { throw FirmwareFailure("Huawei Bluetooth write failed.") }
        let session = huaweiSession
        // Write acknowledgments do not confirm persistent state. Query independently.
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(feature == .latency ? 500 : 200))
            guard session == huaweiSession else { throw FirmwareFailure("The earbuds disconnected during the change.") }
            let actual = try await huaweiRead(feature)
            if matches(actual) { log?("Huawei setting verified: \(feature.rawValue)"); return }
        }
        throw FirmwareFailure("The earbuds did not confirm the change. Their current setting is shown.")
    }
    @MainActor public func editHuaweiSetting(_ feature: HuaweiFeature, side: UInt8 = 1, value: UInt8) async throws {
        try await huaweiOperation {
            // Preserve current capabilities and every other earbud's assignment.
            _ = try await self.huaweiRead(feature)
            let before = self.huaweiSettings
            let packet = try self.huaweiSettings.change(feature, side: side, value: value)
            let readField: UInt8 = [.eq, .latency, .wind].contains(feature) ? 2 : side
            try await self.huaweiChange(feature, packet: packet) { actual in
                guard actual.fields[readField] == [value] else { return false }
                if feature == .noiseCycle { return actual.fields[2] == [value] }
                if feature == .doubleTap, side == 4 {
                    // Firmware mirrors the shared call setting in field 5.
                    return actual.fields[5] == [value] && [UInt8(1), 2].allSatisfy { actual.fields[$0] == before.packets[feature]?.fields[$0] }
                }
                if [.doubleTap, .tripleTap, .longTap].contains(feature) {
                    return [UInt8(1), 2, 4, 5].filter { $0 != side }.allSatisfy { actual.fields[$0] == before.packets[feature]?.fields[$0] }
                }
                if feature == .eq {
                    var settings = HuaweiSettings(); settings.packets[.eq] = actual
                    return settings.customPresets == before.customPresets
                }
                return true
            }
        }
    }
    public func setHuaweiNoise(mode: NoiseMode, level: UInt8? = nil) {
        guard model == .huaweiFreeBudsSE4ANC, connected, noise != nil, !changing else { return }
        if let level, (mode != .anc || !HuaweiSettings.ancLevels.contains(where: { $0.id == level })) { return }
        Task { @MainActor in
            do {
                try await self.changeHuaweiNoise(mode: mode, level: level)
                self.onCommandComplete?(true)
            } catch { self.onCommandComplete?(false) }
        }
    }
    @MainActor public func saveHuaweiEQ(id: UInt8, name: String, gains: [Int], delete: Bool = false) async throws {
        try await huaweiOperation {
            _ = try await self.huaweiRead(.eq)
            if delete, self.huaweiSettings.customPresets?.contains(where: { $0.id == id }) != true {
                throw FirmwareFailure("This custom EQ preset is unavailable.")
            }
            let packet = try self.huaweiSettings.customEQPacket(id: id, name: name, gains: gains, delete: delete)
            let untouched = self.huaweiSettings.customPresets?.filter { $0.id != id }
            try await self.huaweiChange(.eq, packet: packet) { actual in
                var settings = HuaweiSettings(); settings.packets[.eq] = actual
                guard settings.customPresets?.filter({ $0.id != id }) == untouched else { return false }
                if delete { return settings.customPresets?.contains(where: { $0.id == id }) == false }
                return settings.equalizerPreset == id && settings.customPresets?.contains(where: { $0.id == id && $0.gains == gains && $0.name == name }) == true
            }
        }
    }
    @MainActor public func changeHuaweiNoise(mode: NoiseMode, level: UInt8? = nil) async throws {
        if let level, (mode != .anc || !HuaweiSettings.ancLevels.contains(where: { $0.id == level })) {
            throw FirmwareFailure("Unsupported Huawei ANC level.")
        }
        try await huaweiOperation {
            let packet = HuaweiPacket(0x2b04, [1: [mode.rawValue, level ?? (mode == .off ? 0 : 255)]])
            try await self.huaweiChange(.anc, packet: packet) { actual in
                guard let bytes = actual.fields[1], bytes.count == 2 else { return false }
                return bytes[1] == mode.rawValue && (level == nil || bytes[0] == level)
            }
        }
    }

}
