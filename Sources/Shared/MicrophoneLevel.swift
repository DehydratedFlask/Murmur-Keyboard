import Foundation

/// A short rolling history of microphone loudness for the listening waveform.
/// Only normalized loudness values are shared, never audio samples.
struct MicrophoneLevelHistory: Equatable, Sendable {
    static let count = 12
    static let staleAfter: TimeInterval = 0.6
    static let encodedSize = 8 + count

    private(set) var levels: [Float] = Array(repeating: 0, count: count)
    private(set) var updatedAt: TimeInterval = 0
    private var smoothed: Float = 0

    init() {}

    /// Maps RMS loudness onto 0...1, treating room noise as silence.
    static func normalize(rms: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        let floor: Float = -48
        let ceiling: Float = -12
        return min(1, max(0, (decibels - floor) / (ceiling - floor)))
    }

    mutating func push(rms: Float, at time: TimeInterval) {
        let target = Self.normalize(rms: rms)
        // Rise quickly with speech and settle smoothly afterwards.
        let weight: Float = target > smoothed ? 0.7 : 0.35
        smoothed += (target - smoothed) * weight
        if smoothed < 0.02 { smoothed = 0 }
        levels.removeFirst()
        levels.append(smoothed)
        updatedAt = time
    }

    func visibleLevels(at time: TimeInterval) -> [Float] {
        let age = time - updatedAt
        guard updatedAt > 0, age < Self.staleAfter, age > -1 else {
            return Array(repeating: 0, count: Self.count)
        }
        return levels
    }

    func encoded() -> Data {
        var bits = updatedAt.bitPattern.littleEndian
        var data = withUnsafeBytes(of: &bits) { Data($0) }
        data.append(contentsOf: levels.map { UInt8((min(1, max(0, $0)) * 255).rounded()) })
        return data
    }

    init?(encoded data: Data) {
        guard data.count == Self.encodedSize else { return nil }
        let bytes = [UInt8](data)
        var bits: UInt64 = 0
        for index in 0..<8 { bits |= UInt64(bytes[index]) << (8 * UInt64(index)) }
        updatedAt = TimeInterval(bitPattern: bits)
        levels = bytes[8...].map { Float($0) / 255 }
        smoothed = levels.last ?? 0
    }
}

/// A fixed-size file in the App Group that carries the level history between
/// the app and the keyboard without touching preferences on every buffer.
final class MicrophoneLevelChannel: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var descriptor: Int32 = -1

    init(url: URL) { self.url = url }

    deinit { if descriptor >= 0 { close(descriptor) } }

    func write(_ history: MicrophoneLevelHistory) {
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded(create: true) else { return }
        let data = history.encoded()
        _ = data.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
    }

    func read() -> MicrophoneLevelHistory? {
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded(create: false) else { return nil }
        var bytes = [UInt8](repeating: 0, count: MicrophoneLevelHistory.encodedSize)
        let count = pread(descriptor, &bytes, bytes.count, 0)
        guard count == bytes.count else { return nil }
        return MicrophoneLevelHistory(encoded: Data(bytes))
    }

    private func openIfNeeded(create: Bool) -> Bool {
        if descriptor >= 0 { return true }
        descriptor = open(url.path, O_RDWR | (create ? O_CREAT : 0), 0o600)
        return descriptor >= 0
    }
}
