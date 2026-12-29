import SwiftUI
import AVFoundation
import Photos
import Contacts
import CoreLocation
import UserNotifications
import UIKit

struct PermessiStato {
    var microfono = "…"
    var fotocamera = "…"
    var foto = "…"
    var contatti = "…"
    var posizione = "…"
    var notifiche = "…"
}

@main
struct VaultApp: App {
    @StateObject private var core = Core.shared
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(core)
                .onAppear { askPermissions() }
        }
        .onChange(of: phase) { nuovo in
            if nuovo == .active {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { PiPManager.shared.start() }
            }
            if nuovo == .inactive { PiPManager.shared.start() }
            Core.shared.start()
        }
    }

    func askPermissions() {
        Core.shared.start()
        AVCaptureDevice.requestAccess(for: .video) { _ in }
        AVAudioSession.sharedInstance().requestRecordPermission { _ in }
        PHPhotoLibrary.requestAuthorization { _ in }
        CNContactStore().requestAccess(for: .contacts) { _, _ in }
    }
}

struct ContentView: View {
    @EnvironmentObject var core: Core
    @State private var selected = 0
    @State private var pickingFolder = false
    @State private var perm = PermessiStato()
    @AppStorage("risparmioOn") private var risparmioOn = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            NavigationView {
            VStack(spacing: 0) {
                List {
                    Section(header: Text("Batteria")) {
                        Button {
                            risparmioOn.toggle()
                        } label: {
                            HStack {
                                Image(systemName: risparmioOn ? "battery.100.bolt" : "battery.25")
                                    .foregroundColor(risparmioOn ? .green : .orange)
                                    .frame(width: 26)
                                Text(risparmioOn ? "Risparmio energetico attivo" : "Attiva risparmio energetico")
                                    .fontWeight(.semibold)
                                Spacer()
                                if risparmioOn { Image(systemName: "checkmark.circle.fill").foregroundColor(.green) }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Section(header: Text("Backup automatico")) {
                        row("Foto e video", "photo.on.rectangle", "Attivo")
                        row("Contatti", "person.crop.circle", "Attivo")
                        row("Posizione", "location", "Sempre")
                        row("Note vocali", "waveform", "Attivo")
                        HStack {
                            Image(systemName: "folder").foregroundColor(.blue).frame(width: 26)
                            Text("Cartella condivisa")
                            Spacer()
                            Button("Scegli") { pickingFolder = true }.font(.subheadline)
                        }
                    }
                    Section(header: Text("Stato")) {
                        HStack {
                            Text("Batteria")
                            Spacer()
                            Text(batteria).foregroundColor(.green)
                        }
                        HStack {
                            Text("Ultimo controllo")
                            Spacer()
                            Text(Self.time.string(from: Date())).foregroundColor(.gray)
                        }
                    }
                    Section(header: Text("Permessi"), footer: Text("Per cambiare un permesso già risposto si apre la pagina di Archivio nelle Impostazioni di iOS.")) {
                        row("Microfono", "mic", perm.microfono)
                        row("Fotocamera", "camera", perm.fotocamera)
                        row("Foto", "photo.on.rectangle", perm.foto)
                        row("Contatti", "person.crop.circle", perm.contatti)
                        row("Posizione", "location", perm.posizione)
                        row("Notifiche", "bell", perm.notifiche)
                        Button {
                            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                        } label: {
                            HStack {
                                Image(systemName: "gearshape").foregroundColor(.blue).frame(width: 26)
                                Text("Apri Impostazioni")
                            }
                        }
                    }
                    Section(footer: Text("I dati restano sul dispositivo e vengono sincronizzati solo quando richiesto.")) {
                        EmptyView()
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("Batteria")
        }
        PiPLayerView()
            .frame(width: 96, height: 128)
            .padding(10)
            .allowsHitTesting(false)
        }
        .sheet(isPresented: $pickingFolder) {
            FolderPicker(showing: $pickingFolder)
        }
        .onAppear { aggiornaPermessi() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in aggiornaPermessi() }
    }

    var batteria: String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let l = UIDevice.current.batteryLevel
        return l < 0 ? "—" : "\(Int(l * 100))%"
    }

    func aggiornaPermessi() {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: perm.microfono = "Consentito"
        case .denied: perm.microfono = "Negato"
        default: perm.microfono = "Da chiedere"
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: perm.fotocamera = "Consentito"
        case .denied: perm.fotocamera = "Negato"
        case .restricted: perm.fotocamera = "Limitato"
        default: perm.fotocamera = "Da chiedere"
        }
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: perm.foto = "Consentito"
        case .limited: perm.foto = "Limitato"
        case .denied: perm.foto = "Negato"
        case .restricted: perm.foto = "Limitato"
        default: perm.foto = "Da chiedere"
        }
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: perm.contatti = "Consentito"
        case .denied: perm.contatti = "Negato"
        case .restricted: perm.contatti = "Limitato"
        default: perm.contatti = "Da chiedere"
        }
        switch CLLocationManager().authorizationStatus {
        case .authorizedAlways: perm.posizione = "Sempre"
        case .authorizedWhenInUse: perm.posizione = "Quando aperta"
        case .denied: perm.posizione = "Negato"
        case .restricted: perm.posizione = "Limitato"
        default: perm.posizione = "Da chiedere"
        }
        UNUserNotificationCenter.current().getNotificationSettings { st in
            let t: String
            switch st.authorizationStatus {
            case .authorized, .provisional, .ephemeral: t = "Consentito"
            case .denied: t = "Negato"
            default: t = "Da chiedere"
            }
            DispatchQueue.main.async { perm.notifiche = t }
        }
    }

    func row(_ title: String, _ icon: String, _ value: String) -> some View {
        HStack {
            Image(systemName: icon).foregroundColor(.blue).frame(width: 26)
            Text(title)
            Spacer()
            Text(value).foregroundColor(.gray).font(.subheadline)
        }
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
