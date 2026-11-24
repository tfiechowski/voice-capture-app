import AVFoundation

public enum AudioProbe {
    /// Duration in seconds if the file is a readable audio file, otherwise nil.
    /// An interrupted M4A (no `moov` atom) is typically unreadable and returns nil.
    public static func duration(of url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.isNumeric else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return nil }
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return nil }
        return seconds
    }
}
