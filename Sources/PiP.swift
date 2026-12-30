import Foundation
import SwiftUI
import AVFoundation
import AVKit
import CoreMedia
import UIKit

// Finestrella picture-in-picture che tiene viva la fotocamera con l'app in background.
// iOS permette la camera fuori dal primo piano solo dentro una "videochiamata": il PiP e' la scusa.
final class PiPManager: NSObject {
    static let shared = PiPManager()
    let layer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private(set) var ready = false
    var active: Bool { controller?.isPictureInPictureActive ?? false }
    var possible: Bool { controller?.isPictureInPicturePossible ?? false }
    var lastError = ""

    @MainActor
    func setup() {
        if controller != nil { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        layer.videoGravity = .resizeAspectFill
        // il PiP vuole un orologio sul layer (altrimenti parte e fallisce)
        var tb: CMTimebase?
        CMTimebaseCreateWithMasterClock(allocator: kCFAllocatorDefault, masterClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        if let tb = tb {
            CMTimebaseSetTime(tb, time: CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600))
            CMTimebaseSetRate(tb, rate: 1.0)
            layer.controlTimebase = tb
        }
        let src = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer,
                                                            playbackDelegate: self)
        let c = AVPictureInPictureController(contentSource: src)
        c.delegate = self
        c.canStartPictureInPictureAutomaticallyFromInline = true
        controller = c
        ready = true
    }

    func feed(_ sb: CMSampleBuffer) {
        guard ready else { return }
        if layer.status == .failed { layer.flush() }
        if layer.isReadyForMoreMediaData { layer.enqueue(sb) }
    }

    func start() { start(retry: 0) }

    func start(retry: Int) {
        guard let c = controller else { return }
        if c.isPictureInPictureActive { return }
        if c.isPictureInPicturePossible {
            lastError = ""
            c.startPictureInPicture()
            return
        }
        guard retry < 40 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.start(retry: retry + 1)
        }
    }

    // riprova dopo un fallimento, mentre l'app e' ancora in primo piano
    func retrySoft(_ n: Int) {
        guard n > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, !self.active else { return }
            if self.possible { self.controller?.startPictureInPicture() }
            else { self.retrySoft(n - 1) }
        }
    }
}

extension PiPManager: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        Core.shared.recovAdd("pip avviato")
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        Core.shared.recovAdd("pip fermato")
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        lastError = error.localizedDescription
        Core.shared.recovAdd("pip errore: " + error.localizedDescription)
        retrySoft(8)
    }
}

extension PiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool {
        return false
    }
}

// vista minima che ospita il layer (deve stare nell'UI, anche 1x1)
struct PiPLayerView: UIViewRepresentable {
    final class V: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    }
    func makeUIView(context: Context) -> V {
        let v = V()
        let l = PiPManager.shared.layer
        l.frame = v.bounds
        v.layer.addSublayer(l)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            PiPManager.shared.setup()
        }
        return v
    }
    func updateUIView(_ uiView: V, context: Context) {
        PiPManager.shared.layer.frame = uiView.bounds
    }
}
