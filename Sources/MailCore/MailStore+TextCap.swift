import Foundation
import SQLite3
import CalendarCore

// MARK: - Store-wide cap on prefetched text (PLATFORM02-HOOK)
//
// `body_text` + `attachment_text` together stay under one byte budget (sealed size). Over the cap, whole messages
// (body row AND attachment row, so no orphan keeps counting) are evicted oldest-received first, down to a low-water
// mark. The newest evicted `received` becomes a persisted floor: candidate queries (MailStore+BodyText /
// +AttachmentText) and the prefetcher's in-memory queue skip everything at or below it, so evicted rows are not
// fetched again — the prefetch window shrinks to what fits. The floor carries the cap it was set under and is dropped
// when the cap grows or the stored text falls well below the cap (reset / prune / policy tightening emptied it), so
// it can never shrink the window for good. Counts only; no ids are logged.

extension MailStore {
    /// Default budget for prefetched body + attachment text (sealed bytes).
    public static let textCacheCapBytes = 200 * 1024 * 1024
    /// Eviction goes down to this fraction of the cap (hysteresis: one new batch doesn't evict every time).
    public static let textCapLowWater = 0.8
    /// Below this fraction of the cap the floor no longer holds (the table was emptied by something else).
    public static let textCapFloorReset = 0.5
    static let textCapFloorKey = "textcap.floor"

    /// Sealed bytes held by prefetched body + attachment text.
    public func prefetchedTextBytes() throws -> Int {
        let b = try scalarInt("SELECT COALESCE(SUM(length(payload)),0) FROM body_text") ?? 0
        let a = try scalarInt("SELECT COALESCE(SUM(length(payload)),0) FROM attachment_text") ?? 0
        return Int(b + a)
    }

    /// Epoch seconds at or below which prefetch must not fetch (nil = no floor). Self-invalidating, see above.
    public func textCapFloor(capBytes: Int = MailStore.textCacheCapBytes) -> Int64? {
        guard let v = try? value(for: Self.textCapFloorKey) else { return nil }
        let parts = v.split(separator: "|")
        guard parts.count == 2, let floor = Int64(parts[0]), let cap = Int(parts[1]) else {
            try? setValue(nil, for: Self.textCapFloorKey); return nil
        }
        let held = (try? prefetchedTextBytes()) ?? 0
        if capBytes > cap || Double(held) < Double(capBytes) * Self.textCapFloorReset {
            try? setValue(nil, for: Self.textCapFloorKey); return nil
        }
        return floor
    }

    public struct TextCapResult: Sendable, Equatable {
        public var evicted = 0
        public var bytesAfter = 0
        public var floor: Int64?
    }

    /// Evicts oldest-received messages' text until the total is at the low-water mark, when it is over the cap.
    @discardableResult
    public func enforceTextCap(capBytes: Int = MailStore.textCacheCapBytes) throws -> TextCapResult {
        var r = TextCapResult()
        try transaction {
            var total = try prefetchedTextBytes()
            r.bytesAfter = total
            guard total > capBytes else { return }
            let target = Int(Double(capBytes) * Self.textCapLowWater)
            // Orphans (no header; shouldn't exist) sort first via received 0.
            let rows = try query("""
                SELECT b.message_id, COALESCE(m.received, 0), length(b.payload) + COALESCE(length(a.payload), 0)
                FROM body_text b LEFT JOIN messages m ON m.id = b.message_id
                LEFT JOIN attachment_text a ON a.message_id = b.message_id
                ORDER BY COALESCE(m.received, 0) ASC, COALESCE(m.rid, 0) ASC
                """) { s in (sqlite3_column_text(s, 0).map { String(cString: $0) } ?? "", sqlite3_column_int64(s, 1), Int(sqlite3_column_int64(s, 2))) }
            var floor: Int64 = Int64.min
            for (id, received, size) in rows {
                if total <= target { break }
                try run("DELETE FROM body_text WHERE message_id=?", [.text(id)])
                try run("DELETE FROM attachment_text WHERE message_id=?", [.text(id)])
                total -= size; r.evicted += 1; floor = max(floor, received)
            }
            // Attachment rows without a body row (can't be prefetched that way, but never let them count forever).
            if total > target {
                try run("DELETE FROM attachment_text WHERE message_id NOT IN (SELECT message_id FROM body_text)")
                total = try prefetchedTextBytes()
            }
            if r.evicted > 0 {
                let old = (try value(for: Self.textCapFloorKey)).flatMap { $0.split(separator: "|").first.flatMap { Int64($0) } } ?? Int64.min
                let f = max(old, floor)
                try setValue("\(f)|\(capBytes)", for: Self.textCapFloorKey)
                r.floor = f
            }
            r.bytesAfter = total
        }
        if r.evicted > 0 { bumpSearchGeneration() }
        return r
    }
}
