import Foundation

/// 最近截取画面的有界环形缓存。
/// 连续相同画面（指纹一致）只保留一帧，避免沉降轮询把更早的变化挤出历史；容量满时丢弃最旧帧。
public struct FrameRing: Sendable, Equatable {
    public let capacity: Int
    private var storage: [FrameSnapshot] = []
    private var digests: [String] = []

    public init(capacity: Int = 8) {
        self.capacity = max(1, min(64, capacity))
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
    /// 从旧到新排列的最近画面。
    public var frames: [FrameSnapshot] { storage }
    public var frameDigests: [String] { digests }
    public var latest: FrameSnapshot? { storage.last }
    public var latestDigest: String? { digests.last }

    /// 记录一帧；与最近一帧指纹相同（画面没变）时不重复入队并返回 `false`。
    @discardableResult
    public mutating func record(_ frame: FrameSnapshot) -> Bool {
        let digest = FrameFingerprint.digest(of: frame.imageData)
        if digests.last == digest {
            return false
        }
        storage.append(frame)
        digests.append(digest)
        let overflow = storage.count - capacity
        if overflow > 0 {
            storage.removeFirst(overflow)
            digests.removeFirst(overflow)
        }
        return true
    }

    /// 环内最近一帧与 `baselineDigest` 不同的画面；都相同时返回 nil。
    public func latestDifferent(from baselineDigest: String) -> FrameSnapshot? {
        for index in stride(from: digests.count - 1, through: 0, by: -1) where digests[index] != baselineDigest {
            return storage[index]
        }
        return nil
    }

    /// 从新到旧最多 `limit` 帧（返回顺序仍为旧→新）。
    public func recentFrames(limit: Int) -> [FrameSnapshot] {
        guard limit > 0 else { return [] }
        return Array(storage.suffix(limit))
    }
}
