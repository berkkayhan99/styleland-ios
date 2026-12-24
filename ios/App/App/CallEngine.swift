import AVFoundation
import CallKit
import Foundation
import PushKit
import UIKit
import WebKit
import WebRTC

/// Sesli arama, gerçek telefon araması gibi (1.1.0+).
///
///  - Gelen arama Apple'ın arama hattıyla (PushKit) gelir; uygulama kapalı ve telefon kilitliyken de iPhone'un kendi arama
///    ekranı (CallKit) çalar. Yanıtlanınca uygulamayı açmak gerekmez: ses ve bağlantı burada (WebRTC) yürür.
///  - Giden arama da aynı düzenden geçer: kulaklık tuşu, Bluetooth, arka planda sürme ve "Son Aramalar" çalışır.
///  - Ekran web sayfasındadır (styleland → src/lib/call-client.ts); durum `styleland:call` olayıyla bildirilir.
///
/// Hat: wss://styleland.com.tr/api/call-socket (kısa ömürlü anahtar aramayla gelir). Ses iki telefon arasında şifreli akar.
/// Bütün durum ana iş parçacığında okunur/yazılır.
final class CallEngine: NSObject {
    static let shared = CallEngine()

    enum Phase: String { case idle, outgoing, incoming, connecting, active }

    struct Info {
        let id: String
        let uuid: UUID
        let conv: String
        let peerId: String
        let username: String
        let name: String
        let avatar: String?
        let at: Date

        init?(_ d: [String: Any]) {
            guard let id = d["id"] as? String, let uuid = UUID(uuidString: id), let conv = d["conv"] as? String else { return nil }
            let p = d["peer"] as? [String: Any] ?? [:]
            self.id = id
            self.uuid = uuid
            self.conv = conv
            peerId = p["id"] as? String ?? ""
            username = p["username"] as? String ?? ""
            let n = (p["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            name = String((n.isEmpty ? (username.isEmpty ? "Styleland" : username) : n).prefix(60))
            avatar = p["avatar"] as? String
            if let ms = (d["at"] as? NSNumber)?.doubleValue { at = Date(timeIntervalSince1970: ms / 1000) } else { at = Date() }
        }
    }

    static let ringSeconds: TimeInterval = 45
    static let linkSeconds: TimeInterval = 40

    /// CallKit Çin'de kullanılamaz (Apple kuralı): orada bu motor kapalıdır, arama eskisi gibi sayfada ve bildirimle çalışır.
    static let available: Bool = Locale.current.regionCode != "CN"

    /// Yalnız geliştirme derlemesi: yerel test sunucusu ve CallKit'siz deneme (simülatör).
    static var base: String {
        #if DEBUG
        if let b = UserDefaults.standard.string(forKey: "callBase"), !b.isEmpty { return b }
        #endif
        return "https://styleland.com.tr"
    }
    private static var withoutKit: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "callNoKit")
        #else
        return false
        #endif
    }

    private var provider: CXProvider?
    private let controller = CXCallController()
    private var registry: PKPushRegistry?
    private(set) var voipToken: String?

    private var call: Info?
    private var phase: Phase = .idle
    private var caller = false
    private var muted = false
    private var speaker = false
    private var startedAt: Date?
    private var linkAt: Date?
    private var logToken: String?
    private var line: CallLine?
    private var ice: [RTCIceServer] = []
    private var pc: RTCPeerConnection?
    private var track: RTCAudioTrack?
    private var remoteReady = false
    private var pendingIce: [RTCIceCandidate] = []
    private var restarts = 0
    private var ringTimer: Timer?
    private var linkTimer: Timer?
    private var dropTimer: Timer?
    private var ringback: AVAudioPlayer?
    private var audioOn = false
    /// Uygulamadaki "Bitir" düğmesiyle kapatılan arama (telefondan gelen kapatma isteği bizden mi, ayırt etmek için).
    private var ending: UUID?
    /// Kilit tuşuna basıldı: iPhone aramayı kendi listesinden düşürdü, görüşmeyi uygulama sürdürüyor (keepTalking).
    private var detached = false
    private var direct: Bool { Self.withoutKit || detached }

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()
    private static let plain = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    // MARK: - Kurulum

    /// Uygulama her açılışta (arama için arka planda uyandırıldığında da) çağırır.
    func start() {
        guard Self.available, registry == nil else { return }
        let c = CXProviderConfiguration()
        c.supportsVideo = false
        c.maximumCallGroups = 1
        c.maximumCallsPerCallGroup = 1
        c.supportedHandleTypes = [.generic]
        let p = CXProvider(configuration: c)
        p.setDelegate(self, queue: .main)
        // CallKit'siz denemede sağlayıcı hiç kullanılmaz (simülatörün CallKit hizmeti sıfırlanıp aramayı kapatıyor)
        if !Self.withoutKit { provider = p } else { p.invalidate() }

        let audio = RTCAudioSessionConfiguration.webRTC()
        audio.category = AVAudioSession.Category.playAndRecord.rawValue
        audio.mode = AVAudioSession.Mode.voiceChat.rawValue
        audio.categoryOptions = [.allowBluetooth]
        RTCAudioSessionConfiguration.setWebRTC(audio)
        let s = RTCAudioSession.sharedInstance()
        s.useManualAudio = true
        s.isAudioEnabled = false
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        controller.callObserver.setDelegate(self, queue: .main)

        let r = PKPushRegistry(queue: .main)
        r.delegate = self
        r.desiredPushTypes = [.voIP]
        registry = r
    }

    // MARK: - Sayfadan gelen istekler (StyleCallPlugin)

    var state: [String: Any] {
        guard let c = call else { return ["phase": "idle"] }
        var peer: [String: Any] = ["id": c.peerId, "username": c.username, "name": c.name]
        if let a = c.avatar { peer["avatar"] = a }
        var out: [String: Any] = [
            "phase": phase.rawValue, "id": c.id, "conv": c.conv, "peer": peer, "role": caller ? "caller" : "callee",
            "muted": muted, "speaker": speaker,
        ]
        if let s = startedAt { out["startedAt"] = Int(s.timeIntervalSince1970 * 1000) }
        return out
    }

    var busy: Bool { call != nil }

    func beginOutgoing(_ info: Info, token: String, iceList: [Any], logToken: String) -> Bool {
        guard call == nil else { return false }
        reset(info, caller: true, iceList: iceList)
        self.logToken = logToken
        phase = .outgoing
        openLine(token)
        ringTimer = .scheduledTimer(withTimeInterval: Self.ringSeconds + 2, repeats: false) { [weak self] _ in
            guard let self = self, self.phase == .outgoing else { return }
            self.line?.send(["t": "end", "id": info.id])
            self.finish(outcome: "missed", note: "Cevap yok", report: .unanswered)
        }
        emit()
        if Self.withoutKit {
            prepareAudio()
            activateWithoutKit()
            return true
        }
        let handle = CXHandle(type: .generic, value: info.username.isEmpty ? info.name : info.username)
        controller.request(CXTransaction(action: CXStartCallAction(call: info.uuid, handle: handle))) { [weak self] error in
            guard error != nil else { return }
            DispatchQueue.main.async {
                guard let self = self, self.call?.uuid == info.uuid else { return }
                self.line?.send(["t": "end", "id": info.id])
                self.finish(outcome: "missed", note: "Arama başlatılamadı", report: nil)
            }
        }
        return true
    }

    /// Sayfa açıkken gelen arama (push gecikse de telefon hemen çalar). Aynı arama iki kez çalmaz.
    func incomingFromPage(_ info: Info, answer: Bool) {
        if call?.uuid == info.uuid {
            if answer, phase == .incoming { requestAnswer(info.uuid) }
            return
        }
        guard call == nil else { return }
        ring(info, token: nil, iceList: []) { [weak self] ok in
            if ok, answer { self?.requestAnswer(info.uuid) }
        }
    }

    func hangup() {
        guard let c = call else { return }
        if direct { return endedByUser() }
        ending = c.uuid
        controller.request(CXTransaction(action: CXEndCallAction(call: c.uuid))) { [weak self] error in
            guard error != nil else { return }
            DispatchQueue.main.async {
                self?.provider?.reportCall(with: c.uuid, endedAt: nil, reason: .remoteEnded)
                if self?.call?.uuid == c.uuid { self?.endedByUser() }
            }
        }
    }

    func setMuted(_ on: Bool) {
        guard let c = call else { return }
        if direct { return applyMuted(on) }
        controller.request(CXTransaction(action: CXSetMutedCallAction(call: c.uuid, muted: on))) { [weak self] error in
            if error != nil { DispatchQueue.main.async { self?.applyMuted(on) } }
        }
    }

    func setSpeaker(_ on: Bool) -> Bool {
        speaker = on
        applySpeaker()
        emit()
        return speaker
    }

    private func requestAnswer(_ uuid: UUID) {
        if Self.withoutKit {
            prepareAudio()
            answer()
            _ = activateWithoutKit()
            return
        }
        controller.request(CXTransaction(action: CXAnswerCallAction(call: uuid))) { _ in }
    }

    // MARK: - Gelen arama

    private func ring(_ info: Info, token: String?, iceList: [Any], done: @escaping (Bool) -> Void) {
        reset(info, caller: false, iceList: iceList)
        phase = .incoming
        let left = max(1, Self.ringSeconds - Date().timeIntervalSince(info.at))
        ringTimer = .scheduledTimer(withTimeInterval: left, repeats: false) { [weak self] _ in
            guard let self = self, self.phase == .incoming, self.call?.uuid == info.uuid else { return }
            self.finish(outcome: nil, note: nil, report: .unanswered)
        }
        // arayan vazgeçerse ya da başka cihazda açılırsa çalma hemen dursun diye hat çalarken açılır
        openLine(token)
        if Self.withoutKit { return done(true) }
        report(info) { [weak self] error in
            guard let self = self else { return }
            #if DEBUG
            if UserDefaults.standard.string(forKey: "callBase") != nil {
                CallLine.post("/rapor", ["callkit": error.map { "hata: \($0)" } ?? "telefon aramayı kabul etti"])
            }
            #endif
            if error != nil, self.call?.uuid == info.uuid, self.phase == .incoming {
                // Rahatsız Etme ya da engelleme: telefon çalmaz, arayan için arama çalmaya devam eder
                self.finish(outcome: nil, note: nil, report: nil)
            }
            done(error == nil)
        }
    }

    private func report(_ info: Info, _ done: @escaping (Error?) -> Void) {
        let u = CXCallUpdate()
        u.remoteHandle = CXHandle(type: .generic, value: info.username.isEmpty ? info.name : info.username)
        u.localizedCallerName = info.name
        u.hasVideo = false
        u.supportsHolding = false
        u.supportsGrouping = false
        u.supportsUngrouping = false
        u.supportsDTMF = false
        guard let p = provider else { return done(nil) }
        p.reportNewIncomingCall(with: info.uuid, update: u) { e in DispatchQueue.main.async { done(e) } }
    }

    private func answer() {
        guard let c = call, phase == .incoming else { return }
        ringTimer?.invalidate()
        phase = .connecting
        emit()
        let go = { [weak self] in
            guard let self = self, self.call?.uuid == c.uuid, self.phase == .connecting else { return }
            self.openPeer()
            self.line?.send(["t": "accept", "id": c.id])
        }
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: go()
        case .denied:
            line?.send(["t": "decline", "id": c.id])
            finish(outcome: nil, note: "Mikrofon izni gerekli. iPhone'da Ayarlar → Styleland → Mikrofon'dan izin verebilirsin.", report: .failed)
        default:
            AVAudioSession.sharedInstance().requestRecordPermission { ok in
                DispatchQueue.main.async {
                    if ok { return go() }
                    guard self.call?.uuid == c.uuid else { return }
                    self.line?.send(["t": "decline", "id": c.id])
                    self.finish(outcome: nil, note: "Mikrofon izni gerekli. iPhone'da Ayarlar → Styleland → Mikrofon'dan izin verebilirsin.", report: .failed)
                }
            }
        }
    }

    // MARK: - Bitiş

    /// Kullanıcı kapattı / reddetti (arama ekranı, kulaklık tuşu ya da sayfa).
    private func endedByUser() {
        guard let c = call else { return }
        if phase == .incoming {
            line?.send(["t": "decline", "id": c.id])
            finish(outcome: nil, note: "Arama reddedildi", report: nil)
        } else {
            line?.send(["t": "end", "id": c.id])
            finish(outcome: startedAt == nil ? "missed" : "done", note: startedAt == nil && caller ? "Arama iptal edildi" : "Görüşme bitti", report: nil)
        }
    }

    /// `report`: telefon aramanın bittiğini bizden öğrenecekse nedeni (kullanıcı kapattıysa nil).
    private func finish(outcome: String?, note: String?, report: CXCallEndedReason?) {
        guard let c = call else { return }
        if let r = report, !detached { provider?.reportCall(with: c.uuid, endedAt: nil, reason: r) }
        if caller, let t = logToken, let o = outcome {
            CallLine.post("/api/calls/log", ["logToken": t, "outcome": o, "seconds": startedAt.map { Date().timeIntervalSince($0) } ?? 0])
        }
        [ringTimer, linkTimer, dropTimer].forEach { $0?.invalidate() }
        ringTimer = nil
        linkTimer = nil
        dropTimer = nil
        stopRingback()
        pc?.close()
        pc = nil
        track = nil
        line?.close()
        line = nil
        call = nil
        phase = .idle
        logToken = nil
        if direct { deactivateWithoutKit() }
        ending = nil
        detached = false
        UIDevice.current.isProximityMonitoringEnabled = false
        var d: [String: Any] = ["phase": "ended"]
        if let n = note { d["note"] = n }
        StyleCallPlugin.shared?.emit(d)
    }

    private func reset(_ info: Info, caller: Bool, iceList: [Any]) {
        call = info
        ending = nil
        detached = false
        self.caller = caller
        muted = false
        speaker = false
        startedAt = nil
        linkAt = nil
        logToken = nil
        remoteReady = false
        pendingIce = []
        restarts = 0
        ice = Self.servers(iceList)
    }

    private func emit() {
        // kulağa yaklaşınca ekran kararır (yalnız uygulama açıkken anlamlı; CallKit kendi ekranında kendisi yapar)
        UIDevice.current.isProximityMonitoringEnabled = !speaker && (phase == .active || phase == .connecting || phase == .outgoing)
        StyleCallPlugin.shared?.emit(state)
    }

    // MARK: - Hat

    private func openLine(_ token: String?) {
        guard let c = call else { return }
        let l = CallLine(id: c.id, token: token)
        l.onIce = { [weak self, weak l] list in
            // anahtar sayfadan / çerezle alındıysa bağlantı sunucuları da o yanıtla gelir
            guard let self = self, self.line === l, self.pc == nil, self.ice.isEmpty || self.ice.count < list.count else { return }
            self.ice = Self.servers(list)
        }
        l.onMessage = { [weak self, weak l] m in
            guard let self = self, self.line === l else { return }
            self.received(m)
        }
        line = l
        l.open()
    }

    private func received(_ m: [String: Any]) {
        guard let c = call, let t = m["t"] as? String, (m["id"] as? String)?.lowercased() == c.id.lowercased() else { return }
        switch t {
        case "accepted":
            guard caller, pc == nil else { return }
            ringTimer?.invalidate()
            stopRingback()
            phase = .connecting
            emit()
            openPeer()
            offer(restart: false)
        case "handled":
            finish(outcome: nil, note: nil, report: .answeredElsewhere)
        case "gone":
            finish(outcome: startedAt == nil ? nil : "done", note: "Arama sona erdi", report: .remoteEnded)
        case "end":
            ended(m["r"] as? String ?? "hangup")
        case "offer":
            guard !caller, let d = m["d"] as? [String: Any], let sdp = d["sdp"] as? String else { return }
            if pc == nil { openPeer() }
            guard let conn = pc else { return }
            conn.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp)) { [weak self] e in
                DispatchQueue.main.async {
                    guard let self = self, self.pc === conn, e == nil else { return }
                    self.flushIce()
                    conn.answer(for: Self.plain) { sdp, _ in self.send(sdp, "answer", conn) }
                }
            }
        case "answer":
            guard let conn = pc, let d = m["d"] as? [String: Any], let sdp = d["sdp"] as? String else { return }
            conn.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { [weak self] e in
                DispatchQueue.main.async {
                    guard let self = self, self.pc === conn, e == nil else { return }
                    self.flushIce()
                }
            }
        case "ice":
            guard let d = m["d"] as? [String: Any], let cand = d["candidate"] as? String, !cand.isEmpty else { return }
            let i = RTCIceCandidate(sdp: cand, sdpMLineIndex: (d["sdpMLineIndex"] as? NSNumber)?.int32Value ?? 0, sdpMid: d["sdpMid"] as? String)
            if let conn = pc, remoteReady { conn.add(i) { _ in } } else { pendingIce.append(i) }
        default: break
        }
    }

    private func ended(_ r: String) {
        switch r {
        case "declined": finish(outcome: "declined", note: "Arama reddedildi", report: .remoteEnded)
        case "busy": finish(outcome: nil, note: "Şu an başka bir görüşmede", report: .remoteEnded)
        case "cancelled": finish(outcome: nil, note: "Cevapsız arama", report: .unanswered)
        case "timeout": finish(outcome: "missed", note: caller ? "Cevap yok" : "Cevapsız arama", report: .unanswered)
        default:
            let stuck = startedAt == nil && (linkAt.map { Date().timeIntervalSince($0) > 15 } ?? false)
            finish(outcome: startedAt == nil ? "missed" : "done", note: stuck ? Self.noLink : "Görüşme bitti", report: stuck ? .failed : .remoteEnded)
        }
    }

    private static let noLink = "İki telefon arasında bağlantı kurulamadı. Wi-Fi'ye geçip tekrar deneyebilirsiniz."

    // MARK: - Ses bağlantısı (WebRTC)

    static func servers(_ list: [Any]) -> [RTCIceServer] {
        let out: [RTCIceServer] = list.compactMap { item in
            guard let d = item as? [String: Any] else { return nil }
            let urls = (d["urls"] as? [Any])?.compactMap { $0 as? String } ?? (d["urls"] as? String).map { [$0] } ?? []
            if urls.isEmpty { return nil }
            return RTCIceServer(urlStrings: urls, username: d["username"] as? String, credential: d["credential"] as? String)
        }
        return out.isEmpty ? [RTCIceServer(urlStrings: ["stun:stun.cloudflare.com:3478", "stun:stun.l.google.com:19302"])] : out
    }

    private func openPeer() {
        let cfg = RTCConfiguration()
        cfg.iceServers = ice
        cfg.sdpSemantics = .unifiedPlan
        // ağ değişince (Wi-Fi → mobil) yeni yol kendiliğinden aranır
        cfg.continualGatheringPolicy = .gatherContinually
        guard let conn = Self.factory.peerConnection(with: cfg, constraints: Self.plain, delegate: self) else { return }
        let t = Self.factory.audioTrack(with: Self.factory.audioSource(with: Self.plain), trackId: "ses")
        t.isEnabled = !muted
        conn.add(t, streamIds: ["styleland"])
        track = t
        pc = conn
        linkAt = Date()
        linkTimer = .scheduledTimer(withTimeInterval: Self.linkSeconds, repeats: false) { [weak self] _ in
            guard let self = self, self.pc === conn, self.phase != .active, let c = self.call else { return }
            self.line?.send(["t": "end", "id": c.id])
            self.finish(outcome: "missed", note: Self.noLink, report: .failed)
        }
    }

    private func offer(restart: Bool) {
        guard let conn = pc else { return }
        let c = restart ? RTCMediaConstraints(mandatoryConstraints: ["IceRestart": "true"], optionalConstraints: nil) : Self.plain
        conn.offer(for: c) { [weak self] sdp, _ in self?.send(sdp, "offer", conn) }
    }

    private func send(_ sdp: RTCSessionDescription?, _ type: String, _ conn: RTCPeerConnection) {
        guard let sdp = sdp else { return }
        conn.setLocalDescription(sdp) { [weak self] e in
            DispatchQueue.main.async {
                guard let self = self, self.pc === conn, e == nil, let c = self.call else { return }
                self.line?.send(["t": type, "id": c.id, "d": ["type": type, "sdp": sdp.sdp]])
            }
        }
    }

    private func flushIce() {
        remoteReady = true
        let list = pendingIce
        pendingIce = []
        list.forEach { pc?.add($0) { _ in } }
    }

    private func linkState(_ s: RTCIceConnectionState, _ conn: RTCPeerConnection) {
        guard pc === conn, let c = call else { return }
        switch s {
        case .connected, .completed:
            linkTimer?.invalidate()
            dropTimer?.invalidate()
            dropTimer = nil
            restarts = 0
            if startedAt == nil {
                startedAt = Date()
                if caller { provider?.reportOutgoingCall(with: c.uuid, connectedAt: startedAt) }
            }
            if phase != .active {
                phase = .active
                emit()
                #if DEBUG
                measure(conn)
                #endif
            }
        case .failed, .disconnected:
            if caller, restarts < 3, conn.signalingState == .stable {
                let wait: TimeInterval = s == .failed ? 0 : 2.5
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self = self, self.pc === conn, self.restarts < 3 else { return }
                    let now = conn.iceConnectionState
                    guard now == .failed || now == .disconnected else { return }
                    self.restarts += 1
                    self.offer(restart: true)
                }
            }
            if dropTimer == nil {
                dropTimer = .scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
                    guard let self = self, self.pc === conn else { return }
                    self.line?.send(["t": "end", "id": c.id])
                    self.finish(outcome: self.startedAt == nil ? "missed" : "done", note: self.startedAt == nil ? Self.noLink : "Bağlantı koptu", report: .failed)
                }
            }
        default: break
        }
    }

    #if DEBUG
    /// Yalnız yerel test sunucusuyla (callBase): arama sürerken ses paketlerini sayar.
    private func measure(_ conn: RTCPeerConnection) {
        guard UserDefaults.standard.string(forKey: "callBase") != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, self.pc === conn else { return }
            conn.statistics { r in
                var got = 0, sent = 0
                for s in r.statistics.values {
                    if s.type == "inbound-rtp" { got += (s.values["packetsReceived"] as? NSNumber)?.intValue ?? 0 }
                    if s.type == "outbound-rtp" { sent += (s.values["packetsSent"] as? NSNumber)?.intValue ?? 0 }
                }
                DispatchQueue.main.async {
                    CallLine.post("/ses", ["gelen": got, "giden": sent, "mikrofon": AVAudioSession.sharedInstance().isInputAvailable])
                    self.measure(conn)
                }
            }
        }
    }
    #endif

    // MARK: - Ses

    private func prepareAudio() {
        let s = RTCAudioSession.sharedInstance()
        s.lockForConfiguration()
        try? s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        s.unlockForConfiguration()
    }

    private func applySpeaker() {
        guard audioOn else { return }
        let s = RTCAudioSession.sharedInstance()
        s.lockForConfiguration()
        try? s.overrideOutputAudioPort(speaker ? .speaker : .none)
        s.unlockForConfiguration()
    }

    /// Arama ekranındaki "Hoparlör" ya da takılan kulaklık: sayfadaki düğme de güncel kalsın.
    @objc private func routeChanged() {
        DispatchQueue.main.async {
            guard self.call != nil, self.audioOn else { return }
            let on = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
            if on != self.speaker {
                self.speaker = on
                self.emit()
            }
        }
    }

    private func applyMuted(_ on: Bool) {
        muted = on
        track?.isEnabled = !on
        emit()
    }

    private func audioActivated() {
        audioOn = true
        RTCAudioSession.sharedInstance().isAudioEnabled = true
        applySpeaker()
        if caller, phase == .outgoing { playRingback() }
    }

    @discardableResult
    private func activateWithoutKit() -> Bool {
        let s = RTCAudioSession.sharedInstance()
        var ok = true
        s.lockForConfiguration()
        do { try s.setActive(true) } catch { ok = false }
        s.unlockForConfiguration()
        if ok || Self.withoutKit { audioActivated() }
        return ok
    }

    // MARK: - Kilit tuşu

    /// Ses ahizedeyken kilit tuşuna basınca iPhone aramayı kapatır; uygulama bunu engelleyemez, yalnız kapatma isteği gelir.
    /// İstek kilit tuşundan mı: "Bitir"e basılmadı, uygulama ekranda (kendi arama ekranı, Siri, araç vb. değil), ses ahizede
    /// (kulaklık tuşu değil) ve araya başka telefon görüşmesi girmedi ("Bitir ve Yanıtla" değil).
    /// Uygulama ekranda değilken kilit tuşu ile iPhone'un kırmızı düğmesi ayırt edilemez: o zaman arama kapanır.
    private func fromLockButton(_ uuid: UUID) -> Bool {
        guard ending != uuid, phase == .active, UIApplication.shared.applicationState == .active else { return false }
        guard !controller.callObserver.calls.contains(where: { $0.uuid != uuid && !$0.hasEnded }) else { return false }
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInReceiver }
    }

    /// Görüşme sürer: bağlantı aynı kalır, ses iPhone'un arama düzeninden uygulamanın kendi oturumuna geçer (provider didDeactivate).
    /// Bundan sonra kilit tuşu yalnız kilitler; arama uygulamadaki "Bitir" ile ya da karşı taraf kapatınca biter.
    private func keepTalking(_ tries: Int = 4) {
        guard detached, let c = call, !audioOn else { return }
        prepareAudio()
        if activateWithoutKit() { return emit() }
        guard tries > 0 else {
            line?.send(["t": "end", "id": c.id])
            return finish(outcome: "done", note: "Görüşme bitti", report: nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard self?.call?.uuid == c.uuid else { return }
            self?.keepTalking(tries - 1)
        }
    }

    private func deactivateWithoutKit() {
        guard audioOn else { return }
        audioOn = false
        let s = RTCAudioSession.sharedInstance()
        s.isAudioEnabled = false
        s.lockForConfiguration()
        try? s.setActive(false)
        s.unlockForConfiguration()
    }

    /// Arayanın duyduğu çalma sesi (Türkiye: 425 Hz, 1 sn açık · 4 sn kapalı); dosya yok, bellekte üretilir.
    private func playRingback() {
        guard ringback == nil else { return }
        let rate = 8000, total = rate * 5
        var pcm = Data(capacity: total * 2)
        for i in 0 ..< total {
            var v: Int16 = 0
            if i < rate {
                let edge = min(1, Double(min(i, rate - i)) / 160)
                v = Int16(sin(2 * Double.pi * 425 * Double(i) / Double(rate)) * 4500 * edge)
            }
            withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        func u32(_ n: Int) { withUnsafeBytes(of: UInt32(n).littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ n: Int) { withUnsafeBytes(of: UInt16(n).littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8))
        u32(36 + pcm.count)
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16)
        u16(1)
        u16(1)
        u32(rate)
        u32(rate * 2)
        u16(2)
        u16(16)
        wav.append(contentsOf: Array("data".utf8))
        u32(pcm.count)
        wav.append(pcm)
        ringback = try? AVAudioPlayer(data: wav)
        ringback?.numberOfLoops = -1
        ringback?.play()
    }

    private func stopRingback() {
        ringback?.stop()
        ringback = nil
    }
}

// MARK: - iPhone'un arama ekranı (CallKit)

extension CallEngine: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        if let c = call {
            line?.send(["t": "end", "id": c.id])
            finish(outcome: startedAt == nil ? "missed" : "done", note: "Telefon aramayı kapattı", report: nil)
        }
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard let c = call, c.uuid == action.callUUID else { return action.fail() }
        prepareAudio()
        let u = CXCallUpdate()
        u.remoteHandle = action.handle
        u.localizedCallerName = c.name
        u.hasVideo = false
        u.supportsHolding = false
        u.supportsGrouping = false
        u.supportsUngrouping = false
        u.supportsDTMF = false
        action.fulfill()
        provider.reportCall(with: c.uuid, updated: u)
        provider.reportOutgoingCall(with: c.uuid, startedConnectingAt: Date())
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard call?.uuid == action.callUUID, phase == .incoming else { return action.fail() }
        prepareAudio()
        answer()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        if call?.uuid == action.callUUID {
            if fromLockButton(action.callUUID) { detached = true } else { endedByUser() }
        }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        if call?.uuid == action.callUUID { applyMuted(action.isMuted) }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
        audioActivated()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        audioOn = false
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        keepTalking()
    }
}

// MARK: - Araya giren telefon görüşmesi

extension CallEngine: CXCallObserverDelegate {
    /// Görüşmeyi uygulama sürdürürken (kilit tuşundan sonra) başka bir telefon görüşmesi yanıtlanırsa bizimki kapanır.
    func callObserver(_ callObserver: CXCallObserver, callChanged other: CXCall) {
        guard detached, let c = call, other.uuid != c.uuid, other.hasConnected, !other.hasEnded else { return }
        endedByUser()
    }
}

// MARK: - Arama hattı (PushKit)

extension CallEngine: PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        voipToken = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        if type == .voIP { voipToken = nil }
    }

    /// Apple kuralı: gelen her ileti için telefona bir arama bildirilmelidir; aksi hâlde uygulama kapatılır.
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else { return completion() }
        let d = payload.dictionaryPayload
        let info = (d["call"] as? [String: Any]).flatMap { Info($0) }
        guard let c = info else {
            let uuid = UUID()
            let u = CXCallUpdate()
            u.localizedCallerName = "Styleland"
            provider?.reportNewIncomingCall(with: uuid, update: u) { _ in
                self.provider?.reportCall(with: uuid, endedAt: nil, reason: .failed)
                completion()
            }
            return
        }
        // sayfa aynı aramayı daha önce bildirdiyse telefon zaten çalıyor
        if call?.uuid == c.uuid { return report(c) { _ in completion() } }
        // başka görüşme sürüyor ya da arama çoktan bitti: bildirilir ve hemen kapatılır
        if call != nil || Date().timeIntervalSince(c.at) > Self.ringSeconds {
            return report(c) { _ in
                self.provider?.reportCall(with: c.uuid, endedAt: nil, reason: .unanswered)
                completion()
            }
        }
        ring(c, token: d["token"] as? String, iceList: d["ice"] as? [Any] ?? []) { _ in completion() }
    }
}

// MARK: - WebRTC olayları (başka iş parçacığından gelir)

extension CallEngine: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { self.linkState(newState, peerConnection) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        DispatchQueue.main.async {
            guard self.pc === peerConnection, let c = self.call else { return }
            var d: [String: Any] = ["candidate": candidate.sdp, "sdpMLineIndex": Int(candidate.sdpMLineIndex)]
            if let mid = candidate.sdpMid { d["sdpMid"] = mid }
            self.line?.send(["t": "ice", "id": c.id, "d": d])
        }
    }
}

// MARK: - Hat bağlantısı

/// Tek aramanın WebSocket hattı. İletiler kaybolmaz: hat kapalıyken sıraya girer, bağlantı yenilenince gönderilir.
/// Arama bitince son ileti (kapat / reddet) ulaşana dek en çok 8 sn yaşar.
final class CallLine {
    var onMessage: (([String: Any]) -> Void)?
    var onIce: (([Any]) -> Void)?
    private let id: String
    private var token: String?
    private var tokenAt = Date()
    private var task: URLSessionWebSocketTask?
    private var ready = false
    private var outbox: [String] = []
    private var closing = false
    private var dead = false
    private var tries = 0
    private var pinger: Timer?
    private var background = UIBackgroundTaskIdentifier.invalid

    init(id: String, token: String?) {
        self.id = id
        self.token = token
    }

    func open() {
        guard !dead, task == nil else { return }
        // aramayla gelen anahtar 2 dakika geçerlidir; sonrası oturumla yenilenir
        if let t = token, Date().timeIntervalSince(tokenAt) < 100 { return connect(t) }
        token = nil
        Self.request("GET", "/api/calls", nil) { [weak self] d in
            guard let self = self, !self.dead else { return }
            guard let t = d?["token"] as? String else { return self.again() }
            self.token = t
            self.tokenAt = Date()
            if let list = d?["ice"] as? [Any] { self.onIce?(list) }
            self.connect(t)
        }
    }

    private func connect(_ t: String) {
        guard task == nil, var c = URLComponents(string: CallEngine.base + "/api/call-socket") else { return }
        c.scheme = c.scheme == "http" ? "ws" : "wss"
        c.queryItems = [URLQueryItem(name: "t", value: t)]
        guard let url = c.url else { return }
        let w = URLSession.shared.webSocketTask(with: url)
        w.maximumMessageSize = 256 * 1024
        task = w
        w.resume()
        listen(w)
    }

    private func listen(_ w: URLSessionWebSocketTask) {
        w.receive { [weak self] r in
            DispatchQueue.main.async {
                guard let self = self, self.task === w else { return }
                switch r {
                case .failure:
                    self.lost()
                case .success(let m):
                    self.opened()
                    if case .string(let s) = m, let data = s.data(using: .utf8),
                       let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { self.onMessage?(d) }
                    if self.task === w { self.listen(w) }
                }
            }
        }
    }

    /// Sunucu bağlanınca hemen "hello" gönderir; ilk iletiyle hat hazır sayılır.
    private func opened() {
        guard !ready else { return }
        ready = true
        tries = 0
        write(Self.json(["t": "bind", "id": id]))
        let list = outbox
        outbox = []
        list.forEach(write)
        pinger?.invalidate()
        pinger = .scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.write("ping") }
        if closing { finishSoon() }
    }

    func send(_ m: [String: Any]) {
        let s = Self.json(m)
        if ready { write(s) } else { outbox.append(s) }
    }

    private func write(_ s: String) {
        guard let w = task else {
            if s != "ping" { outbox.append(s) }
            return
        }
        w.send(.string(s)) { [weak self] e in
            guard e != nil else { return }
            DispatchQueue.main.async {
                guard let self = self else { return }
                if s != "ping" { self.outbox.append(s) }
                if self.task === w { self.lost() }
            }
        }
    }

    private func lost() {
        ready = false
        task?.cancel()
        task = nil
        pinger?.invalidate()
        again()
    }

    private func again() {
        guard !dead else { return }
        tries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + min(8, Double(tries))) { [weak self] in self?.open() }
    }

    func close() {
        closing = true
        onMessage = nil
        onIce = nil
        background = UIApplication.shared.beginBackgroundTask { [weak self] in self?.kill() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.kill() }
        if ready { finishSoon() }
    }

    private func finishSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if self.outbox.isEmpty { self.kill() } }
    }

    private func kill() {
        guard !dead else { return }
        dead = true
        pinger?.invalidate()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }

    private static func json(_ m: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: m)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func post(_ path: String, _ body: [String: Any]) {
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(bg) }
        request("POST", path, body) { _ in if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }
    }

    /// Yalnız sitenin kendi adresine, uygulamadaki oturum çereziyle.
    static func request(_ method: String, _ path: String, _ body: [String: Any]?, done: @escaping ([String: Any]?) -> Void) {
        guard let url = URL(string: CallEngine.base + path) else { return done(nil) }
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = method
            req.httpShouldHandleCookies = false
            let mine = cookies.filter { $0.domain.hasSuffix("styleland.com.tr") }
            for (k, v) in HTTPCookie.requestHeaderFields(with: mine) { req.setValue(v, forHTTPHeaderField: k) }
            if let b = body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: b)
            }
            URLSession.shared.dataTask(with: req) { data, res, _ in
                let ok = (res as? HTTPURLResponse).map { (200 ..< 300).contains($0.statusCode) } ?? false
                let d = ok ? data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } : nil
                DispatchQueue.main.async { done(d) }
            }.resume()
        }
    }
}
