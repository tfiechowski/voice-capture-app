import AVFoundation
import Observation

/// Plays one recording at a time. Owned by the dependency container, not by a view.
@MainActor
@Observable
final class PlaybackService: NSObject, AVAudioPlayerDelegate {
    private(set) var playingURL: URL?
    private(set) var isPlaying = false
    private(set) var progress: Double = 0
    private var player: AVAudioPlayer?
    private var timer: Task<Void, Never>?

    func toggle(_ url: URL) {
        if playingURL == url, let player {
            if player.isPlaying { player.pause(); isPlaying = false } else { player.play(); isPlaying = true; startTimer() }
            return
        }
        stop()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.play()
            player = p; playingURL = url; isPlaying = true
            startTimer()
        } catch { stop() }
    }

    func stop() {
        timer?.cancel(); player?.stop(); player = nil
        playingURL = nil; isPlaying = false; progress = 0
    }

    private func startTimer() {
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let p = self.player, p.duration > 0 else { return }
                self.progress = p.currentTime / p.duration
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
