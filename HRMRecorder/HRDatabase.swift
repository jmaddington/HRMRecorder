import Foundation
import SQLite3

/// SQLite3 wants a destructor argument; SQLITE_TRANSIENT tells it to copy the
/// bound bytes (the default-imported constant is unusable from Swift).
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Thin, dependency-free wrapper around libsqlite3.
///
/// One row per heart-rate notification, written the moment it arrives.
/// WAL + `synchronous = NORMAL` keeps each insert durable without stalling
/// the ~1 Hz capture stream. All access is funneled through one serial queue.
final class HRDatabase {

    struct SessionInfo: Identifiable, Hashable {
        let id: String
        let startedAt: Date
        // `var`: SessionGraphView freezes a local copy's endedAt if the row
        // is deleted while its detail screen is open (never written back).
        var endedAt: Date?
        let deviceName: String?
        let manufacturer: String?
        let model: String?
        let firmware: String?
        let bodyLocation: String?
        let sampleCount: Int
    }

    let fileURL: URL

    private var db: OpaquePointer?
    private var insertStmt: OpaquePointer?
    private let queue = DispatchQueue(label: "com.hrmrecorder.db")

    init() {
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                    in: .userDomainMask,
                                                    appropriateFor: nil,
                                                    create: true))
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        fileURL = support.appendingPathComponent("hrm.sqlite3")

        queue.sync {
            if sqlite3_open(fileURL.path, &db) != SQLITE_OK {
                assertionFailure("Unable to open database at \(fileURL.path)")
                return
            }
            exec("PRAGMA journal_mode = WAL;")
            exec("PRAGMA synchronous = NORMAL;")
            exec("""
                CREATE TABLE IF NOT EXISTS sessions (
                    id            TEXT PRIMARY KEY,
                    started_at    REAL NOT NULL,
                    ended_at      REAL,
                    device_name   TEXT,
                    manufacturer  TEXT,
                    model         TEXT,
                    firmware      TEXT,
                    body_location TEXT
                );
                """)
            // Migrate older databases that predate the device-info columns.
            for col in ["manufacturer", "model", "firmware", "body_location"]
            where !columnExists("sessions", col) {
                exec("ALTER TABLE sessions ADD COLUMN \(col) TEXT;")
            }
            exec("""
                CREATE TABLE IF NOT EXISTS samples (
                    id          INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id  TEXT NOT NULL,
                    ts          REAL NOT NULL,
                    bpm         INTEGER NOT NULL,
                    rr_ms       TEXT,
                    contact     INTEGER,
                    energy_kj   INTEGER
                );
                """)
            // Migrate databases that predate per-sample device attribution.
            // Existing rows keep device_id NULL — export and session reads
            // fall back to the session's device_* columns, so pre-feature
            // data is byte-for-byte unchanged.
            if !columnExists("samples", "device_id") {
                exec("ALTER TABLE samples ADD COLUMN device_id TEXT;")
            }
            // One row per physical strap, keyed by its CBPeripheral UUID and
            // accumulated via COALESCE like the session device fields. A
            // session may span several straps; per-strap identity lives here.
            exec("""
                CREATE TABLE IF NOT EXISTS devices (
                    id            TEXT PRIMARY KEY,
                    name          TEXT,
                    manufacturer  TEXT,
                    model         TEXT,
                    firmware      TEXT,
                    body_location TEXT,
                    first_seen    REAL NOT NULL
                );
                """)
            exec("CREATE INDEX IF NOT EXISTS idx_samples_session ON samples(session_id);")
            exec("CREATE INDEX IF NOT EXISTS idx_samples_ts ON samples(ts);")
            exec("CREATE INDEX IF NOT EXISTS idx_samples_device ON samples(device_id);")

            sqlite3_prepare_v2(db, """
                INSERT INTO samples (session_id, ts, bpm, rr_ms, contact, energy_kj, device_id)
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """, -1, &insertStmt, nil)
        }
    }

    deinit {
        queue.sync {
            if insertStmt != nil { sqlite3_finalize(insertStmt) }
            if db != nil { sqlite3_close(db) }
        }
    }

    // MARK: - Sessions

    func startSession(deviceName: String?) -> String {
        let id = ISO8601DateFormatter.compact.string(from: Date())
            + "-" + String(UInt16.random(in: 0...UInt16.max), radix: 16)
        queue.async {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(self.db,
                "INSERT INTO sessions (id, started_at, device_name) VALUES (?, ?, ?);",
                -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                if let name = deviceName {
                    sqlite3_bind_text(stmt, 3, name, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 3)
                }
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        return id
    }

    func endSession(_ id: String) {
        queue.async {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(self.db,
                "UPDATE sessions SET ended_at = ? WHERE id = ? AND ended_at IS NULL;",
                -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
                sqlite3_bind_text(stmt, 2, id, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    // AIDEV-NOTE: HRMRecorder-c74 — used when abandoning a session opened by a
    // DIFFERENT install (device-to-device transfer). Wall-clock "now" can be
    // days past the last reading, so close at the final sample's ts instead.
    /// Close `id` at the timestamp of its last sample, falling back to now
    /// for a session that recorded nothing. No-op if already ended.
    func endSessionAtLastSample(_ id: String) {
        queue.async {
            var stmt: OpaquePointer?
            let sql = """
                UPDATE sessions
                   SET ended_at = IFNULL(
                        (SELECT MAX(ts) FROM samples WHERE session_id = ?), ?)
                 WHERE id = ? AND ended_at IS NULL;
                """
            if sqlite3_prepare_v2(self.db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_text(stmt, 3, id, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    /// Attach sensor identity to a session. Device Information characteristics
    /// arrive asynchronously after connect, so this may be called repeatedly
    /// with partial data — COALESCE keeps the first non-null value for each
    /// field rather than clobbering it.
    func setSessionDevice(sessionID: String,
                          manufacturer: String?,
                          model: String?,
                          firmware: String?,
                          bodyLocation: String?) {
        queue.async {
            var stmt: OpaquePointer?
            let sql = """
                UPDATE sessions SET
                    manufacturer  = COALESCE(?, manufacturer),
                    model         = COALESCE(?, model),
                    firmware      = COALESCE(?, firmware),
                    body_location = COALESCE(?, body_location)
                WHERE id = ?;
                """
            if sqlite3_prepare_v2(self.db, sql, -1, &stmt, nil) == SQLITE_OK {
                let bind: (Int32, String?) -> Void = { idx, value in
                    if let v = value {
                        sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_null(stmt, idx)
                    }
                }
                bind(1, manufacturer)
                bind(2, model)
                bind(3, firmware)
                bind(4, bodyLocation)
                sqlite3_bind_text(stmt, 5, sessionID, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    /// Register/accumulate one physical strap's identity, keyed by its
    /// CBPeripheral UUID. Like `setSessionDevice`, Device Information reads
    /// arrive asynchronously and partially, so this is called repeatedly —
    /// `INSERT OR IGNORE` stamps `first_seen` once, then COALESCE keeps the
    /// first non-null value per field rather than clobbering it.
    func setDevice(id: String,
                   name: String?,
                   manufacturer: String?,
                   model: String?,
                   firmware: String?,
                   bodyLocation: String?) {
        queue.async {
            var ins: OpaquePointer?
            if sqlite3_prepare_v2(self.db,
                "INSERT OR IGNORE INTO devices (id, first_seen) VALUES (?, ?);",
                -1, &ins, nil) == SQLITE_OK {
                sqlite3_bind_text(ins, 1, id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(ins, 2, Date().timeIntervalSince1970)
                sqlite3_step(ins)
            }
            sqlite3_finalize(ins)

            var stmt: OpaquePointer?
            let sql = """
                UPDATE devices SET
                    name          = COALESCE(?, name),
                    manufacturer  = COALESCE(?, manufacturer),
                    model         = COALESCE(?, model),
                    firmware      = COALESCE(?, firmware),
                    body_location = COALESCE(?, body_location)
                WHERE id = ?;
                """
            if sqlite3_prepare_v2(self.db, sql, -1, &stmt, nil) == SQLITE_OK {
                let bind: (Int32, String?) -> Void = { idx, value in
                    if let v = value {
                        sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_null(stmt, idx)
                    }
                }
                bind(1, name)
                bind(2, manufacturer)
                bind(3, model)
                bind(4, firmware)
                bind(5, bodyLocation)
                sqlite3_bind_text(stmt, 6, id, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    // MARK: - Samples (hot path — fire and forget on the serial queue)

    /// `deviceID` (the source strap's CBPeripheral UUID) defaults to nil so
    /// every existing call site and the single-strap path stay byte-identical:
    /// a NULL device_id makes export fall back to the session's device_*
    /// columns. Still one fire-and-forget `queue.async` — just one more bind.
    func insertSample(sessionID: String,
                       date: Date,
                       bpm: Int,
                       rr: [Int],
                       contact: Bool?,
                       energyKJ: Int?,
                       deviceID: String? = nil) {
        queue.async {
            guard let stmt = self.insertStmt else { return }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, sessionID, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 3, Int32(bpm))
            if rr.isEmpty {
                sqlite3_bind_null(stmt, 4)
            } else {
                sqlite3_bind_text(stmt, 4, rr.map(String.init).joined(separator: ";"),
                                  -1, SQLITE_TRANSIENT)
            }
            if let c = contact {
                sqlite3_bind_int(stmt, 5, c ? 1 : 0)
            } else {
                sqlite3_bind_null(stmt, 5)
            }
            if let e = energyKJ {
                sqlite3_bind_int(stmt, 6, Int32(e))
            } else {
                sqlite3_bind_null(stmt, 6)
            }
            if let dev = deviceID {
                sqlite3_bind_text(stmt, 7, dev, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 7)
            }
            sqlite3_step(stmt)
        }
    }

    // MARK: - Reads

    func sessions() -> [SessionInfo] {
        queue.sync {
            var out: [SessionInfo] = []
            var stmt: OpaquePointer?
            let sql = """
                SELECT s.id, s.started_at, s.ended_at, s.device_name,
                       s.manufacturer, s.model, s.firmware, s.body_location,
                       (SELECT COUNT(*) FROM samples x WHERE x.session_id = s.id)
                FROM sessions s
                ORDER BY s.started_at DESC;
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                let textOrNil: (Int32) -> String? = { col in
                    sqlite3_column_type(stmt, col) == SQLITE_NULL
                        ? nil : String(cString: sqlite3_column_text(stmt, col))
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = String(cString: sqlite3_column_text(stmt, 0))
                    let started = sqlite3_column_double(stmt, 1)
                    let ended: Date? = sqlite3_column_type(stmt, 2) == SQLITE_NULL
                        ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                    out.append(SessionInfo(id: id,
                                           startedAt: Date(timeIntervalSince1970: started),
                                           endedAt: ended,
                                           deviceName: textOrNil(3),
                                           manufacturer: textOrNil(4),
                                           model: textOrNil(5),
                                           firmware: textOrNil(6),
                                           bodyLocation: textOrNil(7),
                                           sampleCount: Int(sqlite3_column_int(stmt, 8))))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    func session(id: String) -> SessionInfo? {
        sessions().first { $0.id == id }
    }

    func totalSampleCount() -> Int {
        scalarCount("SELECT COUNT(*) FROM samples;", bind: nil)
    }

    func sampleCount(sessionID: String) -> Int {
        scalarCount("SELECT COUNT(*) FROM samples WHERE session_id = ?;", bind: sessionID)
    }

    // MARK: - Graph aggregation (read-only, bounded — HRMRecorder-flq)

    // AIDEV-NOTE: Graph reads are queue.sync and BOUNDED: one SQL aggregate returns bucket rows
    // only — never raw samples — so a 30-day graph costs ~300 small structs, not millions.

    /// One aggregated time bucket for charting. `startDate` is the bucket's
    /// leading edge (`bucketIndex * bucketSeconds`). Only buckets that contain
    /// data are ever produced; consumers detect recording gaps by looking for
    /// non-consecutive `bucketIndex` values (no empty buckets are materialized).
    struct HRBucket: Identifiable, Hashable {
        let bucketIndex: Int64
        let startDate: Date
        let count: Int
        let minBPM: Int
        let avgBPM: Double
        let maxBPM: Int
        var id: Int64 { bucketIndex }
    }

    /// Hard cap on rows one graph query may return. Callers scale
    /// `bucketSeconds` for ≤ ~400 buckets; the LIMIT makes a bad window/width
    /// combination degrade (truncate) instead of ballooning memory.
    /// AIDEV-NOTE: HRGRAPH-DB02 — cap keeps the NEWEST buckets (DESC LIMIT, reversed in Swift);
    /// ASC would silently drop the most recent data — the worst cut for a trailing time-series.
    private static let maxGraphBuckets = 2048

    /// Aggregate samples into fixed-width time buckets in one SQL pass:
    /// COUNT/MIN/AVG/MAX(bpm) grouped by `floor(ts / bucketSeconds)`.
    /// `sessionID == nil` spans every session (and therefore every strap).
    /// `from` is inclusive, `to` exclusive, matching `exportCSV`'s bounds.
    func bucketedSamples(sessionID: String?,
                         from: Date,
                         to: Date,
                         bucketSeconds: Double) -> [HRBucket] {
        let width = max(1.0, bucketSeconds)
        assert(to.timeIntervalSince(from) / width <= Double(Self.maxGraphBuckets) + 1,
               "bucketSeconds too fine for window — result will truncate")
        return queue.sync {
            var out: [HRBucket] = []
            var stmt: OpaquePointer?
            // AIDEV-NOTE: CAST truncates toward zero; ts is epoch seconds (> 0) so this is floor().
            var sql = """
                SELECT CAST(ts / ? AS INTEGER) AS bucket,
                       COUNT(*), MIN(bpm), AVG(bpm), MAX(bpm)
                FROM samples
                WHERE ts >= ? AND ts < ?
                """
            if sessionID != nil { sql += " AND session_id = ?" }
            // DESC + LIMIT keeps the newest buckets when over cap (HRGRAPH-DB02);
            // reversed below so callers still receive the series ascending.
            sql += " GROUP BY bucket ORDER BY bucket DESC LIMIT \(Self.maxGraphBuckets);"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_double(stmt, 1, width)
                sqlite3_bind_double(stmt, 2, from.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 3, to.timeIntervalSince1970)
                if let sid = sessionID {
                    sqlite3_bind_text(stmt, 4, sid, -1, SQLITE_TRANSIENT)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let index = sqlite3_column_int64(stmt, 0)
                    out.append(HRBucket(
                        bucketIndex: index,
                        startDate: Date(timeIntervalSince1970: Double(index) * width),
                        count: Int(sqlite3_column_int(stmt, 1)),
                        minBPM: Int(sqlite3_column_int(stmt, 2)),
                        avgBPM: sqlite3_column_double(stmt, 3),
                        maxBPM: Int(sqlite3_column_int(stmt, 4))))
                }
            }
            sqlite3_finalize(stmt)
            if out.count == Self.maxGraphBuckets {
                NSLog("[HRMRecorder] graph bucket query hit row cap; series may be truncated [HRGRAPH-DB01]")
            }
            out.reverse()   // DESC query order -> ascending for callers
            return out
        }
    }

    /// One recorded reading, exactly as stored.
    struct Reading: Equatable {
        let date: Date
        let bpm: Int
    }

    /// The raw reading closest to `date`, or nil if none lies within `tolerance` seconds.
    /// AIDEV-NOTE: HRGRAPH-READ01 — two LIMIT 1 seeks on idx_samples_ts. The unary + on session_id
    /// keeps SQLite off idx_samples_session, which would scan and sort the entire session.
    func nearestReading(to date: Date, within tolerance: TimeInterval,
                        sessionID: String?) -> Reading? {
        let target = date.timeIntervalSince1970
        return queue.sync {
            func seek(_ bounds: String, _ order: String, _ lo: Double, _ hi: Double) -> Reading? {
                let filter = sessionID == nil ? "" : " AND +session_id = ?"
                let sql = "SELECT ts, bpm FROM samples WHERE \(bounds)\(filter) ORDER BY ts \(order) LIMIT 1;"
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    NSLog("[HRMRecorder] nearest reading query failed to prepare [HRGRAPH-READ02]")
                    return nil
                }
                sqlite3_bind_double(stmt, 1, lo)
                sqlite3_bind_double(stmt, 2, hi)
                if let sid = sessionID { sqlite3_bind_text(stmt, 3, sid, -1, SQLITE_TRANSIENT) }
                guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
                return Reading(date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                               bpm: Int(sqlite3_column_int(stmt, 1)))
            }
            let before = seek("ts >= ? AND ts <= ?", "DESC", target - tolerance, target)
            let after = seek("ts > ? AND ts <= ?", "ASC", target, target + tolerance)
            guard let before else { return after }
            guard let after else { return before }
            return date.timeIntervalSince(before.date) <= after.date.timeIntervalSince(date)
                ? before : after
        }
    }

    /// First/last sample timestamps across all sessions — the cheapest "does
    /// any data exist, and when" probe, used by graph empty states. Two
    /// single-aggregate queries so SQLite's MIN/MAX index optimization can
    /// serve each from `idx_samples_ts` without a scan.
    func sampleExtent() -> (first: Date, last: Date)? {
        queue.sync {
            func scalarTS(_ sql: String) -> Double? {
                var stmt: OpaquePointer?
                var value: Double?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                   sqlite3_step(stmt) == SQLITE_ROW,
                   sqlite3_column_type(stmt, 0) != SQLITE_NULL {
                    value = sqlite3_column_double(stmt, 0)
                }
                sqlite3_finalize(stmt)
                return value
            }
            guard let lo = scalarTS("SELECT MIN(ts) FROM samples;"),
                  let hi = scalarTS("SELECT MAX(ts) FROM samples;") else { return nil }
            return (Date(timeIntervalSince1970: lo), Date(timeIntervalSince1970: hi))
        }
    }

    // MARK: - Upload (read-only, bounded — Server Sync Protocol v1)

    // AIDEV-NOTE: These feed SyncUploader (ju3.4). All `queue.sync` and all
    // bounded — the fire-and-forget insert hot path above is untouched.
    // Field names/shapes mirror SYNC_PROTOCOL.md §6 (epoch-seconds `ts`,
    // verbatim `rr_ms`, nullable strap identity). client_* are the app's
    // own natural keys; the server assigns its own PKs.

    struct DeviceRow {
        let clientDeviceID: String
        let name: String?
        let manufacturer: String?
        let model: String?
        let firmware: String?
        let bodyLocation: String?
        let firstSeen: Double          // epoch seconds
    }

    struct SessionRow {
        let clientSessionID: String
        let startedAt: Double          // epoch seconds
        let endedAt: Double?           // nil while recording
        let deviceName: String?
        let manufacturer: String?
        let model: String?
        let firmware: String?
        let bodyLocation: String?
    }

    struct SampleRow {
        let clientSampleID: Int        // samples.id (the sync cursor)
        let clientSessionID: String
        let clientDeviceID: String?
        let ts: Double                 // epoch seconds, sub-second kept
        let bpm: Int
        let rrMs: String?              // verbatim "812;806"
        let contact: Int?              // 1 / 0 / nil
        let energyKJ: Int?
    }

    /// Highest `samples.id` currently *stored*, or 0 when empty. Note this
    /// DROPS when `deleteFullySyncedSessions` prunes rows — for the ceiling
    /// the sync cursor is allowed to reach use `highestAllocatedSampleID()`.
    func maxSampleID() -> Int {
        queue.sync {
            var stmt: OpaquePointer?
            var value = 0
            if sqlite3_prepare_v2(db, "SELECT IFNULL(MAX(id), 0) FROM samples;",
                                   -1, &stmt, nil) == SQLITE_OK,
               sqlite3_step(stmt) == SQLITE_ROW {
                value = Int(sqlite3_column_int64(stmt, 0))
            }
            sqlite3_finalize(stmt)
            return value
        }
    }

    // AIDEV-NOTE: HRMRecorder-59s — the cursor's hard ceiling. Reads the
    // AUTOINCREMENT high-water mark from `sqlite_sequence`, which (unlike
    // MAX(id)) never drops when rows are pruned, because AUTOINCREMENT never
    // reuses an id. A cursor above this claims the server acked ids this
    // install has never issued, which can only come from another writer.
    /// Highest `samples.id` this install has ever **allocated**, surviving
    /// row deletion. Falls back to `MAX(id)` on a DB that has never inserted.
    func highestAllocatedSampleID() -> Int {
        queue.sync {
            var stmt: OpaquePointer?
            var value = 0
            let sql = """
                SELECT IFNULL(
                    (SELECT seq FROM sqlite_sequence WHERE name = 'samples'),
                    (SELECT IFNULL(MAX(id), 0) FROM samples));
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
               sqlite3_step(stmt) == SQLITE_ROW {
                value = Int(sqlite3_column_int64(stmt, 0))
            }
            sqlite3_finalize(stmt)
            return value
        }
    }

    // AIDEV-NOTE: HRMRecorder-abr — cursor repair must probe the session the
    // cursor SITS IN, not the newest session. The newest session is usually
    // the one recording right now, whose samples are not on the server yet,
    // so its max_client_sample_id is 0 and a naive `serverMax < cursor` test
    // rewinds the cursor to 0 on every single sync pass.
    /// The session owning the greatest sample id at or below `id`, or nil
    /// when no stored sample is that low (empty DB, or all pruned).
    func sessionID(forSampleAtOrBefore id: Int) -> String? {
        queue.sync {
            var stmt: OpaquePointer?
            var out: String?
            let sql = """
                SELECT session_id FROM samples
                WHERE id <= ? ORDER BY id DESC LIMIT 1;
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, sqlite3_int64(id))
                if sqlite3_step(stmt) == SQLITE_ROW {
                    out = String(cString: sqlite3_column_text(stmt, 0))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    /// One bounded page of samples with `id > afterID`, ascending, capped at
    /// `limit` (the uploader passes ≤ the server batch cap so memory stays
    /// bounded — nothing is buffered beyond one page).
    func samplesForUpload(afterID: Int, limit: Int) -> [SampleRow] {
        queue.sync {
            var out: [SampleRow] = []
            out.reserveCapacity(min(limit, 1024))
            var stmt: OpaquePointer?
            let sql = """
                SELECT id, session_id, ts, bpm, rr_ms, contact, energy_kj, device_id
                FROM samples WHERE id > ? ORDER BY id LIMIT ?;
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, sqlite3_int64(afterID))
                sqlite3_bind_int(stmt, 2, Int32(max(0, limit)))
                let textOrNil: (Int32) -> String? = { col in
                    sqlite3_column_type(stmt, col) == SQLITE_NULL
                        ? nil : String(cString: sqlite3_column_text(stmt, col))
                }
                let intOrNil: (Int32) -> Int? = { col in
                    sqlite3_column_type(stmt, col) == SQLITE_NULL
                        ? nil : Int(sqlite3_column_int(stmt, col))
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(SampleRow(
                        clientSampleID: Int(sqlite3_column_int64(stmt, 0)),
                        clientSessionID: String(cString: sqlite3_column_text(stmt, 1)),
                        clientDeviceID: textOrNil(7),
                        ts: sqlite3_column_double(stmt, 2),
                        bpm: Int(sqlite3_column_int(stmt, 3)),
                        rrMs: textOrNil(4),
                        contact: intOrNil(5),
                        energyKJ: intOrNil(6)))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    /// Every session (bounded by recording count, not sample volume). The
    /// uploader posts these whole — they are small and idempotent.
    func sessionsForUpload() -> [SessionRow] {
        queue.sync {
            var out: [SessionRow] = []
            var stmt: OpaquePointer?
            let sql = """
                SELECT id, started_at, ended_at, device_name,
                       manufacturer, model, firmware, body_location
                FROM sessions ORDER BY started_at;
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                let textOrNil: (Int32) -> String? = { col in
                    sqlite3_column_type(stmt, col) == SQLITE_NULL
                        ? nil : String(cString: sqlite3_column_text(stmt, col))
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(SessionRow(
                        clientSessionID: String(cString: sqlite3_column_text(stmt, 0)),
                        startedAt: sqlite3_column_double(stmt, 1),
                        endedAt: sqlite3_column_type(stmt, 2) == SQLITE_NULL
                            ? nil : sqlite3_column_double(stmt, 2),
                        deviceName: textOrNil(3),
                        manufacturer: textOrNil(4),
                        model: textOrNil(5),
                        firmware: textOrNil(6),
                        bodyLocation: textOrNil(7)))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    /// Every known physical strap (bounded by strap count).
    func devicesForUpload() -> [DeviceRow] {
        queue.sync {
            var out: [DeviceRow] = []
            var stmt: OpaquePointer?
            let sql = """
                SELECT id, name, manufacturer, model, firmware,
                       body_location, first_seen
                FROM devices ORDER BY first_seen;
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                let textOrNil: (Int32) -> String? = { col in
                    sqlite3_column_type(stmt, col) == SQLITE_NULL
                        ? nil : String(cString: sqlite3_column_text(stmt, col))
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(DeviceRow(
                        clientDeviceID: String(cString: sqlite3_column_text(stmt, 0)),
                        name: textOrNil(1),
                        manufacturer: textOrNil(2),
                        model: textOrNil(3),
                        firmware: textOrNil(4),
                        bodyLocation: textOrNil(5),
                        firstSeen: sqlite3_column_double(stmt, 6)))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    // MARK: - Maintenance

    func deleteSession(_ id: String) {
        queue.async {
            self.run("DELETE FROM samples WHERE session_id = ?;", text: id)
            self.run("DELETE FROM sessions WHERE id = ?;", text: id)
        }
    }

    func deleteAll() {
        queue.async {
            self.exec("DELETE FROM samples;")
            self.exec("DELETE FROM sessions;")
            self.exec("VACUUM;")
        }
    }

    /// Deletes every ended session whose samples are all ≤ `uploadedThroughID`
    /// (i.e. confirmed on the server), excluding `activeSessionID` if given.
    /// Sync cursor is not touched — subsequent uploads continue from where
    /// they left off. Returns the number of sessions deleted. Synchronous so
    /// the UI can surface the count.
    @discardableResult
    func deleteFullySyncedSessions(uploadedThroughID: Int,
                                   excluding activeSessionID: String?) -> Int {
        queue.sync {
            // 1) Collect candidate session ids inside one logical pass.
            var ids: [String] = []
            var stmt: OpaquePointer?
            let sql = """
                SELECT s.id FROM sessions s
                WHERE s.ended_at IS NOT NULL
                  AND s.id != IFNULL(?, '')
                  AND NOT EXISTS (
                        SELECT 1 FROM samples x
                        WHERE x.session_id = s.id AND x.id > ?);
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                if let active = activeSessionID {
                    sqlite3_bind_text(stmt, 1, active, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 1)
                }
                sqlite3_bind_int64(stmt, 2, sqlite3_int64(uploadedThroughID))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    ids.append(String(cString: sqlite3_column_text(stmt, 0)))
                }
            }
            sqlite3_finalize(stmt)
            guard !ids.isEmpty else { return 0 }

            // 2) Delete in one transaction. Per-id binds keep this safe
            //    regardless of how many sessions match.
            exec("BEGIN;")
            for id in ids {
                run("DELETE FROM samples WHERE session_id = ?;", text: id)
                run("DELETE FROM sessions WHERE id = ?;", text: id)
            }
            exec("COMMIT;")
            return ids.count
        }
    }

    // MARK: - CSV export

    /// Streams matching rows into a CSV file in the temp directory and returns
    /// its URL. Pass `nil` to export every session.
    /// Export samples as CSV. `from`/`to` (when given) bound `samples.ts`
    /// inclusively-from / exclusively-to, so a caller passing start-of-day
    /// and start-of-next-day gets whole calendar days. Both nil = full
    /// history (unchanged legacy behavior). When a date range is supplied
    /// but matches no samples, no file is written and nil is returned.
    /// `deviceID` (a strap's CBPeripheral UUID) optionally restricts the
    /// export to one strap; default nil = every strap in scope. Combined with
    /// the existing per-session / date-range predicates.
    func exportCSV(sessionID: String?,
                   from: Date? = nil,
                   to: Date? = nil,
                   deviceID: String? = nil) -> URL? {
        queue.sync {
            let stamp = ISO8601DateFormatter.compact.string(from: Date())
            let name = sessionID.map { "HRM_\($0).csv" } ?? "HRM_all_\(stamp).csv"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)

            guard FileManager.default.createFile(atPath: url.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: url) else { return nil }
            defer { try? handle.close() }

            handle.write(Data("timestamp_iso,unix_seconds,session_id,device_name,manufacturer,model,firmware,body_location,bpm,rr_ms,sensor_contact,energy_kj,device_id,device_strap_name\n".utf8))

            var stmt: OpaquePointer?
            // Per-sample strap identity (devices d) takes precedence; when
            // device_id is NULL (old data / single-strap) every COALESCE
            // falls back to the session row, so the first 12 columns are
            // byte-identical to pre-feature exports. device_id and
            // device_strap_name are appended (never reorder existing cols).
            let cols = """
                s.ts, s.session_id,
                COALESCE(d.name,          e.device_name)   AS device_name,
                COALESCE(d.manufacturer,  e.manufacturer)  AS manufacturer,
                COALESCE(d.model,         e.model)         AS model,
                COALESCE(d.firmware,      e.firmware)      AS firmware,
                COALESCE(d.body_location, e.body_location) AS body_location,
                s.bpm, s.rr_ms, s.contact, s.energy_kj,
                s.device_id, d.name AS device_strap_name
                """
            var predicates: [String] = []
            if sessionID != nil { predicates.append("s.session_id = ?") }
            if from != nil      { predicates.append("s.ts >= ?") }
            if to != nil        { predicates.append("s.ts < ?") }
            if deviceID != nil  { predicates.append("s.device_id = ?") }
            let whereClause = predicates.isEmpty
                ? "" : " WHERE " + predicates.joined(separator: " AND ")
            let sql = "SELECT \(cols) FROM samples s "
                + "LEFT JOIN sessions e ON e.id = s.session_id "
                + "LEFT JOIN devices  d ON d.id = s.device_id"
                + "\(whereClause) ORDER BY s.ts ASC;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            var bindIdx: Int32 = 1
            if let sid = sessionID {
                sqlite3_bind_text(stmt, bindIdx, sid, -1, SQLITE_TRANSIENT); bindIdx += 1
            }
            if let from = from {
                sqlite3_bind_double(stmt, bindIdx, from.timeIntervalSince1970); bindIdx += 1
            }
            if let to = to {
                sqlite3_bind_double(stmt, bindIdx, to.timeIntervalSince1970); bindIdx += 1
            }
            if let deviceID = deviceID {
                sqlite3_bind_text(stmt, bindIdx, deviceID, -1, SQLITE_TRANSIENT); bindIdx += 1
            }

            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let field: (Int32) -> String = { col in
                sqlite3_column_type(stmt, col) == SQLITE_NULL
                    ? "" : Self.csvEscape(String(cString: sqlite3_column_text(stmt, col)))
            }
            var buffer = ""
            var rowCount = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                rowCount += 1
                let ts = sqlite3_column_double(stmt, 0)
                let sid = field(1)
                let deviceName = field(2)
                let manufacturer = field(3)
                let model = field(4)
                let firmware = field(5)
                let bodyLoc = field(6)
                let bpm = sqlite3_column_int(stmt, 7)
                let rr = field(8)   // route through csvEscape (was raw)
                let contact = sqlite3_column_type(stmt, 9) == SQLITE_NULL
                    ? "" : String(sqlite3_column_int(stmt, 9))
                let energy = sqlite3_column_type(stmt, 10) == SQLITE_NULL
                    ? "" : String(sqlite3_column_int(stmt, 10))
                let deviceID = field(11)
                let deviceStrap = field(12)
                let isoStr = iso.string(from: Date(timeIntervalSince1970: ts))
                buffer += "\(isoStr),\(ts),\(sid),\(deviceName),\(manufacturer),\(model),\(firmware),\(bodyLoc),\(bpm),\(rr),\(contact),\(energy),\(deviceID),\(deviceStrap)\n"
                if buffer.utf8.count > 64 * 1024 {
                    handle.write(Data(buffer.utf8))
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty { handle.write(Data(buffer.utf8)) }
            sqlite3_finalize(stmt)

            // A filtered export (date range or device) that matched nothing
            // yields no file rather than a header-only CSV.
            if rowCount == 0, from != nil || to != nil || deviceID != nil {
                try? handle.close()
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return url
        }
    }

    // MARK: - Private helpers (must be called on `queue`)

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    /// RFC-4180 quoting so a field can't break the CSV layout. `;` is
    /// included because `rr_ms` joins multiple R-R intervals with it and `;`
    /// is the list separator in many European spreadsheet locales — quoting
    /// keeps such a field a single cell there. Quoting extra fields is always
    /// valid RFC 4180, so a strict comma parser still round-trips.
    private static func csvEscape(_ s: String) -> String {
        guard s.contains(where: {
            $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" || $0 == ";"
        }) else { return s }
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private func columnExists(_ table: String, _ column: String) -> Bool {
        var stmt: OpaquePointer?
        var found = false
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if String(cString: sqlite3_column_text(stmt, 1)) == column { found = true }
            }
        }
        sqlite3_finalize(stmt)
        return found
    }

    private func run(_ sql: String, text: String) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func scalarCount(_ sql: String, bind: String?) -> Int {
        queue.sync {
            var stmt: OpaquePointer?
            var value = 0
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                if let b = bind { sqlite3_bind_text(stmt, 1, b, -1, SQLITE_TRANSIENT) }
                if sqlite3_step(stmt) == SQLITE_ROW { value = Int(sqlite3_column_int(stmt, 0)) }
            }
            sqlite3_finalize(stmt)
            return value
        }
    }
}

extension ISO8601DateFormatter {
    /// Filename-safe timestamp, e.g. `20260518T143012Z`.
    static let compact: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withYear, .withMonth, .withDay,
                           .withTime, .withTimeZone]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()
}

#if DEBUG
// AIDEV-NOTE: Fixture seeding helpers — only compiled into Debug. Used by
// SessionFixtures.swift behind the -HRMSeedFakeSessions launch arg so the
// sessions list / CSV-export views have realistic data for screenshots.
extension HRDatabase {

    /// True if a session row with this id already exists. Used to keep the
    /// fixture seeder idempotent across app restarts.
    func sessionExists(id: String) -> Bool {
        queue.sync {
            var stmt: OpaquePointer?
            var found = false
            if sqlite3_prepare_v2(db,
                "SELECT 1 FROM sessions WHERE id = ? LIMIT 1;",
                -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
                found = sqlite3_step(stmt) == SQLITE_ROW
            }
            sqlite3_finalize(stmt)
            return found
        }
    }

    /// Insert a complete historical session row with caller-supplied
    /// timestamps and identity. The normal `startSession` always stamps
    /// `Date()`; fixtures need backdated `started_at` / `ended_at`.
    func seedSession(id: String, startedAt: Date, endedAt: Date,
                     deviceName: String?, manufacturer: String?,
                     model: String?, firmware: String?, bodyLocation: String?) {
        queue.sync {
            var stmt: OpaquePointer?
            let sql = """
                INSERT OR IGNORE INTO sessions
                    (id, started_at, ended_at, device_name,
                     manufacturer, model, firmware, body_location)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?);
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 2, startedAt.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 3, endedAt.timeIntervalSince1970)
                let bind: (Int32, String?) -> Void = { idx, value in
                    if let v = value {
                        sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_null(stmt, idx)
                    }
                }
                bind(4, deviceName)
                bind(5, manufacturer)
                bind(6, model)
                bind(7, firmware)
                bind(8, bodyLocation)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    /// Bulk-insert fixture samples in one transaction. Avoid for production
    /// capture — the real path uses fire-and-forget `insertSample` so it
    /// never blocks the 1 Hz ingest. This is fixture-only and runs `sync`.
    struct FixtureSample {
        let sessionID: String
        let ts: Date
        let bpm: Int
        let rr: [Int]
        let contact: Bool?
        let deviceID: String?
    }

    func seedSamples(_ samples: [FixtureSample]) {
        guard !samples.isEmpty else { return }
        queue.sync {
            sqlite3_exec(db, "BEGIN;", nil, nil, nil)
            var stmt: OpaquePointer?
            let sql = """
                INSERT INTO samples
                    (session_id, ts, bpm, rr_ms, contact, energy_kj, device_id)
                VALUES (?, ?, ?, ?, ?, NULL, ?);
                """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                for s in samples {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, s.sessionID, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_double(stmt, 2, s.ts.timeIntervalSince1970)
                    sqlite3_bind_int(stmt, 3, Int32(s.bpm))
                    if s.rr.isEmpty {
                        sqlite3_bind_null(stmt, 4)
                    } else {
                        sqlite3_bind_text(stmt, 4,
                            s.rr.map(String.init).joined(separator: ";"),
                            -1, SQLITE_TRANSIENT)
                    }
                    if let c = s.contact {
                        sqlite3_bind_int(stmt, 5, c ? 1 : 0)
                    } else {
                        sqlite3_bind_null(stmt, 5)
                    }
                    if let dev = s.deviceID {
                        sqlite3_bind_text(stmt, 6, dev, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_null(stmt, 6)
                    }
                    sqlite3_step(stmt)
                }
            }
            sqlite3_finalize(stmt)
            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        }
    }
}
#endif
