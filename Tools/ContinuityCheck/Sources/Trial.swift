import Foundation

/// The permission prompt, the device picker, and the first audio sample are
/// three separate signals. Only samples from the selected route count.
struct Trial {
    let start = ProcessInfo.processInfo.systemUptime
    var askedPermission = false
    var usedPicker = false
    var firstSampleMS: Int?
    var hasSignal = false

    var path: String {
        if usedPicker { return "Device picker" }
        if askedPermission { return "Permission prompt" }
        return "Direct"
    }

    mutating func received(peak: Float, at time: TimeInterval) {
        if firstSampleMS == nil { firstSampleMS = Int(max(0, time - start) * 1000) }
        // A little room noise is enough. This tests the audio connection, not speech recognition.
        if peak > 0.0001 { hasSignal = true }
    }

    var result: String {
        guard let firstSampleMS else { return "No audio frames" }
        let what = hasSignal ? "Sound received" : "Silent audio"
        return "\(what) · \(path) · \(firstSampleMS) ms"
    }
}
