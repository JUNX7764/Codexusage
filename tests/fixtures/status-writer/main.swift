import Foundation
import os

let writing = DispatchSemaphore(value: 0)
let resume = DispatchSemaphore(value: 0)
let events = OSAllocatedUnfairLock(initialState: [Int]())
let writer = StatusSnapshotWriter { data in
    precondition(!Thread.isMainThread)
    let snapshot = try JSONSerialization.jsonObject(with: data) as! [String: Int]
    let value = snapshot["generation"]!
    if events.withLock({ $0.isEmpty }) {
        writing.signal()
        precondition(resume.wait(timeout: .now() + 5) == .success)
    }
    let shouldFail = events.withLock { values in
        values.append(value)
        return values == [1, 3]
    }
    if shouldFail { throw CocoaError(.fileWriteUnknown) }
}
writer.submit(["generation": 1])
precondition(writing.wait(timeout: .now() + 5) == .success)
// 磁盘阻塞时并发提交，恢复后只写最后一份，主线程提交不等磁盘。
DispatchQueue.concurrentPerform(iterations: 32) { i in
    writer.submit(["generation": 100 + i])
}
writer.submit(["generation": 2])
writer.submit(["generation": 3])
resume.signal()
writer.waitForWrites()
writer.submit(["generation": 3])
writer.waitForWrites()
writer.submit(["generation": 3])
writer.waitForWrites()
precondition(events.withLock { $0 } == [1, 3, 3], "busy snapshots, retry, or write deduplication failed")

// Volatile key deduplication + heartbeat + semantic change immediate write
let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
let currentClock: @Sendable () -> Date = { clock.withLock { $0 } }
func advanceClock(_ seconds: TimeInterval) { clock.withLock { $0.addTimeInterval(seconds) } }

let persistedData = OSAllocatedUnfairLock(initialState: [[String: String]]())
var persisted: [[String: String]] { persistedData.withLock { $0 } }
let volatileWriter = StatusSnapshotWriter(volatileKeys: ["lastAttemptAt"], heartbeatInterval: 300, now: currentClock) { data in
    precondition(!Thread.isMainThread)
    let obj = try JSONSerialization.jsonObject(with: data) as! [String: String]
    persistedData.withLock { $0.append(obj) }
}

// 1. Initial write persists full snapshot including volatile key
volatileWriter.submit(["line1": "5H 80%", "lastAttemptAt": "2026-11-25T00:00:00Z"])
volatileWriter.waitForWrites()
precondition(persisted.count == 1 && persisted[0]["lastAttemptAt"] == "2026-11-25T00:00:00Z", "initial volatile write failed")

// 2. Snapshots differing only in lastAttemptAt within heartbeat window do NOT write
advanceClock(10)
volatileWriter.submit(["line1": "5H 80%", "lastAttemptAt": "2026-11-25T00:00:10Z"])
volatileWriter.waitForWrites()
advanceClock(280)
volatileWriter.submit(["line1": "5H 80%", "lastAttemptAt": "2026-11-25T00:04:50Z"])
volatileWriter.waitForWrites()
precondition(persisted.count == 1, "volatile-only changes triggered redundant disk writes")

// 3. After heartbeat interval elapses, write occurs with latest lastAttemptAt
advanceClock(15)
volatileWriter.submit(["line1": "5H 80%", "lastAttemptAt": "2026-11-25T00:05:05Z"])
volatileWriter.waitForWrites()
precondition(persisted.count == 2 && persisted[1]["lastAttemptAt"] == "2026-11-25T00:05:05Z", "heartbeat write did not fire")

// 4. Semantic field change within heartbeat window writes immediately
advanceClock(10)
volatileWriter.submit(["line1": "5H 75%", "lastAttemptAt": "2026-11-25T00:05:15Z"])
volatileWriter.waitForWrites()
precondition(persisted.count == 3 && persisted[2]["line1"] == "5H 75%" && persisted[2]["lastAttemptAt"] == "2026-11-25T00:05:15Z",
             "semantic change did not write immediately")

// Simulate successful 10s polls, including the nested timestamps used by the app.
func pollWrites(ignoring keys: Set<String>) -> [Int] {
    let writes = OSAllocatedUnfairLock(initialState: [Int]())
    let sink = StatusSnapshotWriter(volatileKeys: keys, now: currentClock) { data in
        let fields = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let times = fields["quotaLastSuccess"] as! [String: Int]
        writes.withLock { $0.append(times["sevenDay"]!) }
    }
    for tick in 0...61 {
        sink.submit(["lastAttemptAt": tick, "quotaLastSuccess": ["fiveHour": tick, "sevenDay": tick],
                     "line1": tick == 61 ? "5H 79%" : "5H 80%"])
        sink.waitForWrites()
        advanceClock(10)
    }
    return writes.withLock { $0 }
}
let before = pollWrites(ignoring: ["lastAttemptAt"])
let after = pollWrites(ignoring: StatusSnapshotWriter.pollingTimestamps)
precondition(before.count == 62 && after == [0, 30, 60, 61], "quota poll or heartbeat deduplication failed")
print("Stable quota over 10 minutes: \(before.count - 1) -> \(after.count - 1) writes. Next quota change written immediately.")
