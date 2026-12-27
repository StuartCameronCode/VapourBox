// What Apple's AVFoundation reads from each file's format description.
import AVFoundation

let done = DispatchSemaphore(value: 0)
Task {
    for path in CommandLine.arguments.dropFirst() {
        do {
            let track = try await AVURLAsset(url: URL(fileURLWithPath: path)).loadTracks(withMediaType: .video)[0]
            for d in try await track.load(.formatDescriptions) {
                let e = CMFormatDescriptionGetExtensions(d) as! [String: Any]
                let hex = { (k: String) in (e[k] as? Data)?.map { String(format: "%02x", $0) }.joined() ?? "none" }
                print("\(path): display \(hex("MasteringDisplayColorVolume"))  light \(hex("ContentLightLevelInfo"))")
            }
        } catch { print("\(path): \(error)") }
    }
    done.signal()
}
done.wait()
