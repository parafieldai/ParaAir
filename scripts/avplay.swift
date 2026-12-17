// Headless stand-in for "QuickTime streams a big file": AVFoundation (the framework
// QuickTime Player uses) opens the file, plays 5 s, seeks to given fractions and plays
// again. Prints one JSON object of timings. Usage: avplay <file> [fraction ...]
import AVFoundation
import Foundation

func now() -> Double { Date().timeIntervalSince1970 }
func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

let args = CommandLine.arguments
let url = URL(fileURLWithPath: args[1])
let fractions = args.count > 2 ? args[2...].compactMap(Double.init) : [0.5, 0.9]
var out: [String: Any] = ["file": url.path]
let t0 = now()

let asset = AVURLAsset(url: url)
let sem = DispatchSemaphore(value: 0)
var duration = 0.0
Task {
    do {
        let (playable, d) = try await asset.load(.isPlayable, .duration)
        out["playable"] = playable
        duration = d.seconds
    } catch { out["loadError"] = "\(error)" }
    sem.signal()
}
while sem.wait(timeout: .now()) == .timedOut { spin(0.01) }
out["asset_load_s"] = now() - t0
out["duration_s"] = duration

let item = AVPlayerItem(asset: asset)
let player = AVPlayer(playerItem: item)
player.isMuted = true
player.automaticallyWaitsToMinimizeStalling = true
var stalls = 0
let obs = NotificationCenter.default.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: nil) { _ in stalls += 1 }

func waitReady(_ limit: Double) -> Double? {
    let s = now()
    while now() - s < limit {
        if item.status == .readyToPlay { return now() - s }
        if item.status == .failed { out["itemError"] = "\(String(describing: item.error))"; return nil }
        spin(0.01)
    }
    return nil
}
// Time from play() until the clock has advanced `secs` of media time.
func playFor(_ secs: Double, limit: Double) -> (first: Double?, total: Double?) {
    let start = player.currentTime().seconds
    let s = now()
    var first: Double? = nil
    player.play()
    while now() - s < limit {
        let c = player.currentTime().seconds
        if first == nil, c > start + 0.04 { first = now() - s }
        if c >= start + secs { player.pause(); return (first, now() - s) }
        spin(0.01)
    }
    player.pause()
    return (first, nil)
}

out["ready_s"] = waitReady(120)
let p0 = playFor(5, limit: 120)
out["start_first_frame_s"] = p0.first
out["play5s_wall_s"] = p0.total
out["open_to_playing_s"] = now() - t0 - (p0.total ?? 0) + (p0.first ?? 0)

var seeks: [[String: Any]] = []
for f in fractions {
    let target = CMTime(seconds: duration * f, preferredTimescale: 600)
    let s = now()
    let done = DispatchSemaphore(value: 0)
    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in done.signal() }
    while done.wait(timeout: .now()) == .timedOut { if now() - s > 120 { break }; spin(0.01) }
    let seekDone = now() - s
    let p = playFor(3, limit: 120)
    seeks.append(["fraction": f, "seek_s": seekDone, "first_frame_after_seek_s": p.first.map { seekDone + $0 } as Any,
                  "play3s_wall_s": p.total as Any])
}
out["seeks"] = seeks
out["stalls"] = stalls
out["total_s"] = now() - t0
NotificationCenter.default.removeObserver(obs)
let data = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
print(String(data: data, encoding: .utf8)!)
