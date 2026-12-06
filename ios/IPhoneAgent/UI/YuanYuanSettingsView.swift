import CoreBluetooth
import SwiftUI

/// Bluetooth GATT client for Board A (任沅沅 voice assistant).
/// Works even when Board A has no Wi-Fi, so you can switch networks, adjust volume/persona,
/// and manage 任沅沅's persistent NVS long-term memories directly from the Deyao app.
@MainActor final class YuanYuanLink: NSObject, ObservableObject {
    static let shared = YuanYuanLink()

    static let serviceUUID = CBUUID(string: "7975616E-0001-4D59-8000-00805F9B34FB")
    static let rxUUID      = CBUUID(string: "7975616E-0002-4D59-8000-00805F9B34FB")
    static let txUUID      = CBUUID(string: "7975616E-0003-4D59-8000-00805F9B34FB")

    @Published var connected = false
    @Published var scanning = false
    @Published var statusText = "未连接"
    @Published var wifiConnected = false
    @Published var ssid = ""
    @Published var ip = ""
    @Published var volume: Double = 25
    @Published var relayHost = ""
    @Published var persona = ""
    @Published var tempC: Double?
    @Published var humPct: Double?
    @Published var battPct: Int?
    @Published var memories: [String] = []
    @Published var feedback: String?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var rxLineBuf = Data()
    private var pendingMems: [String] = []
    private var wantConnect = false

    private override init() { super.init() }

    func startScanAndConnect() {
        feedback = nil
        wantConnect = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
        guard let c = central else { return }
        if c.state == .poweredOn {
            beginScan(c)
        } else {
            statusText = "正在打开蓝牙..."
        }
    }

    func disconnect() {
        wantConnect = false
        scanning = false
        central?.stopScan()
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
        cleanupLink("已断开")
    }

    func refresh() {
        send("status")
        pendingMems = []
        send("mem list")
    }

    func saveWifi(ssid: String, pass: String) {
        let obj: [String: String] = ["ssid": ssid, "pass": pass]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return }
        feedback = "正在发送 Wi-Fi 配置..."
        send("wifi \(json)")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self.connected { self.send("status") }
        }
    }

    func saveVolume(_ val: Int) {
        send("vol \(max(5, min(80, val)))")
    }

    func saveRelayHost(_ host: String) {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        send(h.isEmpty ? "relay" : "relay \(h)")
        feedback = h.isEmpty ? "已设为自动发现控制板" : "已更新控制板地址"
    }

    func savePersona(_ text: String) {
        let p = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        send(p.isEmpty ? "persona" : "persona \(p)")
        feedback = "已保存补充设定"
    }

    func addMemory(_ text: String) {
        let clean = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        send("mem add \(clean)")
        pendingMems = []
        send("mem list")
    }

    func deleteMemory(at offsets: IndexSet) {
        for idx in offsets.sorted(by: >) {
            send("mem del \(idx)")
        }
        pendingMems = []
        send("mem list")
    }

    func clearMemories() {
        send("mem clear")
        memories = []
        feedback = "已清空长期记忆"
    }

    private func beginScan(_ c: CBCentralManager) {
        scanning = true
        statusText = "正在搜索 YuanYuan..."
        c.scanForPeripherals(withServices: [Self.serviceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        // Also allow matching by name if scan-response UUID is delayed
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if self.scanning && !self.connected {
                c.stopScan()
                self.scanning = false
                self.statusText = "未搜到 YuanYuan，请确认板 A 已通电"
            }
        }
    }

    private func cleanupLink(_ reason: String) {
        connected = false
        rxChar = nil
        peripheral = nil
        rxLineBuf.removeAll()
        statusText = reason
    }

    private func send(_ line: String) {
        guard let p = peripheral, let rx = rxChar, let data = (line + "\n").data(using: .utf8) else { return }
        let chunk = max(20, min(180, p.maximumWriteValueLength(for: .withoutResponse)))
        var off = 0
        while off < data.count {
            let end = min(off + chunk, data.count)
            p.writeValue(data.subdata(in: off..<end), for: rx, type: .withoutResponse)
            off = end
        }
    }

    private func handleLine(_ line: String) {
        if line.hasPrefix("status ") {
            let jsonStr = String(line.dropFirst(7))
            if let data = jsonStr.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                wifiConnected = (obj["wifi"] as? Int ?? 0) == 1
                ssid = obj["ssid"] as? String ?? ""
                ip = obj["ip"] as? String ?? ""
                if let v = obj["vol"] as? Int { volume = Double(v) }
                relayHost = obj["relay"] as? String ?? ""
                persona = obj["persona"] as? String ?? ""
                tempC = obj["temp"] as? Double
                humPct = obj["hum"] as? Double
                battPct = obj["batt"] as? Int
                statusText = wifiConnected ? "已连接 · Wi-Fi 正常" : "蓝牙已连 · 等待配网"
            }
        } else if line == "mem end" {
            memories = pendingMems
            pendingMems = []
        } else if line.hasPrefix("mem ") {
            let rest = String(line.dropFirst(4))
            if let sp = rest.firstIndex(of: " ") {
                pendingMems.append(String(rest[rest.index(after: sp)...]))
            }
        } else if line == "ok wifi" {
            feedback = "Wi-Fi 已下发，沅沅正在重连..."
        } else if line == "ok mem" {
            feedback = "长期记忆已同步到板 A"
        } else if line.hasPrefix("err ") {
            feedback = "执行失败：\(line.dropFirst(4))"
        }
    }

    private func receiveBytes(_ data: Data) {
        rxLineBuf.append(data)
        while let nl = rxLineBuf.firstIndex(of: 0x0A) {
            let slice = rxLineBuf.prefix(upTo: nl)
            rxLineBuf.removeSubrange(...nl)
            if let line = String(data: slice, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
                handleLine(line)
            }
        }
    }
}

extension YuanYuanLink: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn, self.wantConnect, !self.connected {
                self.beginScan(central)
            } else if central.state != .poweredOn {
                self.cleanupLink("蓝牙未开启")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in
            guard self.scanning else { return }
            self.scanning = false
            central.stopScan()
            self.peripheral = peripheral
            peripheral.delegate = self
            self.statusText = "正在连接 YuanYuan..."
            central.connect(peripheral, options: nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.statusText = "正在发现服务..."
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.cleanupLink("已断开")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.cleanupLink("连接失败，请重试")
        }
    }
}

extension YuanYuanLink: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard let svc = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else { return }
            peripheral.discoverCharacteristics([Self.rxUUID, Self.txUUID], for: svc)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            for c in service.characteristics ?? [] {
                if c.uuid == Self.rxUUID { self.rxChar = c }
                if c.uuid == Self.txUUID { peripheral.setNotifyValue(true, for: c) }
            }
            if self.rxChar != nil {
                self.connected = true
                self.statusText = "蓝牙已连接"
                self.refresh()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        Task { @MainActor in
            self.receiveBytes(data)
        }
    }
}

/// Settings › 沅沅语音板 (Board A): unified native Apple Settings UI matching Board B's BoardSettingsView.
struct YuanYuanSettingsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var link: YuanYuanLink

    @State private var wifiSSID = ""
    @State private var wifiPass = ""
    @State private var newMemory = ""
    @State private var relayDraft = ""
    @State private var personaDraft = ""
    @State private var syncedDrafts = false

    var body: some View {
        List {
            HeaderSection {
                HStack {
                    SettingsLabel(title: "蓝牙连接", symbol: "dot.radiowaves.left.and.right",
                                  color: link.connected ? .green : .orange)
                    Spacer()
                    if link.scanning {
                        ProgressView()
                    } else {
                        Text(link.statusText).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if link.connected {
                    LabeledContent("Wi-Fi 网络", value: link.wifiConnected ? "\(link.ssid) (\(link.ip))" : "未连接")
                    if let t = link.tempC, let h = link.humPct {
                        LabeledContent("室内温湿度",
                                       value: String(format: "%.1f℃ · %.0f%% (电量 %d%%)", t, h, link.battPct ?? 0))
                    }
                    HStack {
                        Button("刷新状态") { link.refresh() }
                        Spacer()
                        Button("断开连接", role: .destructive) { link.disconnect() }
                    }
                } else {
                    Button { link.startScanAndConnect() } label: {
                        SettingsLabel(title: LocalizedStringKey(link.scanning ? "正在搜索 YuanYuan..." : "蓝牙连接沅沅（板 A）"),
                                      symbol: "antenna.radiowaves.left.and.right", color: .blue)
                    }
                    .disabled(link.scanning)
                }
                if let fb = link.feedback {
                    Text(fb).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("设备状态")
            } footer: {
                Text("更换路由器或外出连热点时，先通过蓝牙连上两块板子，再直接下发新的 2.4 GHz Wi-Fi 即可，无需电脑。")
            }

            if link.connected {
                HeaderSection {
                    LabeledContent("Wi-Fi 名称") {
                        TextField("2.4 GHz Wi-Fi 名称", text: $wifiSSID)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("Wi-Fi 密码") {
                        SecureField("输入密码", text: $wifiPass)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Button {
                        let s = wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !s.isEmpty else { return }
                        WiFiPasswords.set(wifiPass, for: s)
                        link.saveWifi(ssid: s, pass: wifiPass)
                    } label: {
                        SettingsLabel(title: "发送到沅沅语音板", symbol: "wifi", color: .blue)
                    }
                    .disabled(wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if app.board.connected {
                        Button {
                            let s = wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !s.isEmpty else { return }
                            WiFiPasswords.set(wifiPass, for: s)
                            link.saveWifi(ssid: s, pass: wifiPass)
                            app.startLanJoin(ssid: s, pass: wifiPass, remember: true)
                        } label: {
                            SettingsLabel(title: "一键同时配给两块板子", symbol: "rectangle.2.swap", color: .indigo)
                        }
                        .disabled(wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    Text("Wi-Fi 配网")
                } footer: {
                    Text("两块 ESP32-S3 均仅支持 2.4 GHz Wi-Fi。配好后两块板会自动通过局域网 mDNS 互相发现，无需改 IP。")
                }

                HeaderSection {
                    HStack {
                        TextField("添加一条长期记忆（如：叫我德耀）", text: $newMemory)
                        Button("添加") {
                            link.addMemory(newMemory)
                            newMemory = ""
                        }
                        .disabled(newMemory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if link.memories.isEmpty {
                        Text("暂无长期记忆").foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(link.memories.enumerated()), id: \.offset) { _, item in
                            Text(item)
                        }
                        .onDelete { offsets in link.deleteMemory(at: offsets) }
                    }
                    if !link.memories.isEmpty {
                        Button("清空全部记忆", role: .destructive) { link.clearMemories() }
                    }
                } header: {
                    Text("沅沅长期记忆 (\(link.memories.count))")
                } footer: {
                    Text("永久保存在板 A 芯片内，断电不丢。除了在这里编辑，平时直接对沅沅说「沅沅，记住……」她也会自动记下来。")
                }

                HeaderSection {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SettingsLabel(title: "扬声器音量", symbol: "speaker.wave.2.fill", color: .pink)
                            Spacer()
                            Text("\(Int(link.volume))%").foregroundStyle(.secondary)
                        }
                        Slider(value: $link.volume, in: 5...80, step: 5) { editing in
                            if !editing { link.saveVolume(Int(link.volume)) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("补充人设 / 说话风格").font(.subheadline)
                        TextField("例如：称呼我德耀，回答简洁温柔", text: $personaDraft)
                        Button("保存设定") { link.savePersona(personaDraft) }
                            .font(.subheadline)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("控制板地址") {
                            TextField("留空自动发现", text: $relayDraft)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Button("保存控制板地址") { link.saveRelayHost(relayDraft) }
                            .font(.subheadline)
                    }
                } header: {
                    Text("语音与联动")
                } footer: {
                    Text("控制板地址留空时，沅沅会自动通过 iphone-agent.local 找到板 B；如果路由器屏蔽 mDNS，可在此手动填写板 B 的局域网 IP。")
                }
            }
        }
        .navigationTitle("沅沅语音板")
        .onAppear {
            if wifiSSID.isEmpty {
                let candidate = !link.ssid.isEmpty ? link.ssid : (LanMemory.lastSSID ?? "")
                wifiSSID = candidate
                if let saved = WiFiPasswords.get(candidate) { wifiPass = saved }
            }
            if !link.connected && !link.scanning {
                link.startScanAndConnect()
            }
        }
        .onReceive(link.$ssid) { s in
            if wifiSSID.isEmpty && !s.isEmpty {
                wifiSSID = s
                if let saved = WiFiPasswords.get(s) { wifiPass = saved }
            }
        }
        .onReceive(link.$persona) { p in
            if !syncedDrafts && link.connected { personaDraft = p }
        }
        .onReceive(link.$relayHost) { r in
            if !syncedDrafts && link.connected { relayDraft = r; syncedDrafts = true }
        }
    }
}
