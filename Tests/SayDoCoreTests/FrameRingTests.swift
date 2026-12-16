import Foundation
import Testing
@testable import SayDoCore

@Suite("帧环")
struct FrameRingTests {
    private func frame(_ byte: UInt8, sequence: UInt64) -> FrameSnapshot {
        testFrame(sequence: sequence, imageData: Data([0xFF, 0xD8, byte, 0xD9]))
    }

    @Test("连续相同画面只保留一帧，不同画面依次入环")
    func coalescesDuplicateFrames() {
        var ring = FrameRing(capacity: 4)
        let first = ring.record(frame(1, sequence: 1))
        let duplicate = ring.record(frame(1, sequence: 2))
        let duplicateAgain = ring.record(frame(1, sequence: 3))
        let changed = ring.record(frame(2, sequence: 4))
        #expect(first)
        #expect(!duplicate)
        #expect(!duplicateAgain)
        #expect(changed)
        #expect(ring.frames.map(\.sequence) == [1, 4])
        #expect(ring.count == 2)
        #expect(ring.latest?.sequence == 4)
        #expect(ring.frameDigests.count == 2)
        #expect(ring.frameDigests[0] != ring.frameDigests[1])
        #expect(ring.latestDigest == FrameFingerprint.digest(of: frame(2, sequence: 4).imageData))
    }

    @Test("超过容量时淘汰最旧帧")
    func evictsOldestWhenFull() {
        var ring = FrameRing(capacity: 3)
        for index in 1...5 {
            ring.record(frame(UInt8(index), sequence: UInt64(index)))
        }
        #expect(ring.frames.map(\.sequence) == [3, 4, 5])
        #expect(ring.recentFrames(limit: 2).map(\.sequence) == [4, 5])
        #expect(ring.recentFrames(limit: 0).isEmpty)
    }

    @Test("按指纹查找最近一帧不同于基线的画面")
    func findsLatestDifferentFromBaseline() {
        var ring = FrameRing(capacity: 4)
        ring.record(frame(1, sequence: 1))
        ring.record(frame(2, sequence: 2))
        let baseline = FrameFingerprint.digest(of: frame(2, sequence: 2).imageData)
        #expect(ring.latestDifferent(from: baseline)?.sequence == 1)
        let unknown = FrameFingerprint.digest(of: frame(9, sequence: 9).imageData)
        #expect(ring.latestDifferent(from: unknown)?.sequence == 2)
        #expect(FrameRing(capacity: 0).capacity == 1)
        #expect(FrameRing(capacity: 999).capacity == 64)
    }
}
