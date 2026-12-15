import Foundation
import SQLite3

struct TelemetryLogBucket: Identifiable, Codable, Sendable {
    let id: Int64
    let timestamp: Date
    let maxCPUTemp: Double?
    let maxGPUTemp: Double?
    let avgWatts: Double?
    let avgRAMUsedGB: Double
    let avgCPUPercent: Double
    let maxPingMs: Double?
    let maxUDPMs: Double?
    let maxGatewayMs: Double?
    let dropCount: Int
    let udpDropCount: Int
    let sampleCount: Int
    let avgGameFPS: Double?
    let minGameFPS: Double?
    let avgGameVRAMMB: Double?
    let avgGameRAMMB: Double?
    let maxGameFrameMs: Double?
    let maxBatteryTemp: Double?
    let avgChargerInWatts: Double?
    let avgBatteryNetWatts: Double?
    let avgSystemLoadWatts: Double?
    let avgChargerLossWatts: Double?
}

struct TelemetryLogStatus: Sendable {
    let isRecording: Bool
    let sampleCount: Int
    let pendingCount: Int
    let oldestTimestamp: Date?
    let newestTimestamp: Date?
    let diskSizeBytes: Int64
    let totalDrops: Int
    let maxCPUTemp: Double?
    let maxGPUTemp: Double?
    let maxWatts: Double?
    let databasePath: String

    static let empty = TelemetryLogStatus(
        isRecording: true,
        sampleCount: 0,
        pendingCount: 0,
        oldestTimestamp: nil,
        newestTimestamp: nil,
        diskSizeBytes: 0,
        totalDrops: 0,
        maxCPUTemp: nil,
        maxGPUTemp: nil,
        maxWatts: nil,
        databasePath: ""
    )
}

/// Persistent SQLite WAL telemetry recorder keeping up to 24 hours of 1Hz hardware + network
/// snapshots with batched writes (every 15s) and automatic retention pruning.
actor TelemetryLogStore {
    static let shared = TelemetryLogStore()

    static let retentionSeconds: TimeInterval = 86_400
    static let flushBatchSize: Int = 15
    static let pruneIntervalSeconds: TimeInterval = 300
    static let defaultsKey = "SwiftSensors.telemetryLoggingEnabled.v1"

    private var db: OpaquePointer?
    private var pendingBuffer: [TelemetrySnapshot] = []
    private var isRecordingEnabled: Bool
    private var lastPruneDate: Date = .distantPast
    private let databaseURL: URL

    private init() {
        let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.databaseURL = docsURL.appendingPathComponent("SwiftSensors_Telemetry_24h.sqlite")
        if UserDefaults.standard.object(forKey: Self.defaultsKey) == nil {
            self.isRecordingEnabled = true
        } else {
            self.isRecordingEnabled = UserDefaults.standard.bool(forKey: Self.defaultsKey)
        }
    }

    func getRecordingEnabled() -> Bool {
        self.isRecordingEnabled
    }

    func setRecordingEnabled(_ enabled: Bool) {
        self.isRecordingEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.defaultsKey)
        if !enabled {
            self.flushNow()
        }
    }

    func record(_ snapshot: TelemetrySnapshot) {
        guard self.isRecordingEnabled else { return }
        self.pendingBuffer.append(snapshot)
        if self.pendingBuffer.count >= Self.flushBatchSize {
            self.flushNow()
        }
    }

    func flushNow() {
        guard !self.pendingBuffer.isEmpty else { return }
        guard let db = self.openDatabaseIfNeeded() else { return }

        let batch = self.pendingBuffer
        self.pendingBuffer.removeAll(keepingCapacity: true)

        let insertSQL = """
            INSERT OR REPLACE INTO telemetry_samples (
                ts, cpu_temp, gpu_temp, peak_temp, cpu_pct, ram_used_gb, ram_pct,
                watts, battery_pct, is_charging, thermal_state,
                ping_ms, icmp_ms, udp_ms, tcp_ms, gateway_ms, jitter_ms,
                is_lost, is_udp_lost, is_gw_lost, is_vpn, dl_bps, ul_bps, target_host,
                game_fps, game_vram_mb, game_ram_mb, game_name,
                game_frame_ms, screen_max_fps, is_low_power, is_pip_active,
                battery_temp, charger_ext, charger_in_w, charger_in_v, charger_in_a,
                battery_net_w, battery_v, battery_a, system_load_w, charger_loss_w,
                adapter_max_w, controller_max_w, is_bypass, is_charge_thermal_limit, cycle_count,
                is_icmp_lost, is_tcp_lost, p50_ms, p95_ms, p99_ms, loss_pct_120s,
                jetsam_rem_mb, net_iface
            ) VALUES (
                ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
                ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
            );
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return
        }
        defer { sqlite3_finalize(stmt) }

        self.executePragmaOrSQL("BEGIN IMMEDIATE;", on: db)

        for snap in batch {
            let cp = snap.chargingPower
            sqlite3_bind_double(stmt, 1, snap.timestamp.timeIntervalSince1970)
            self.bindOptionalDouble(stmt, index: 2, value: snap.cpuTemperature)
            self.bindOptionalDouble(stmt, index: 3, value: snap.gpuTemperature)
            self.bindOptionalDouble(stmt, index: 4, value: snap.peakTemperature)
            sqlite3_bind_double(stmt, 5, snap.cpuTotalPercent)
            sqlite3_bind_double(stmt, 6, snap.memoryUsedGB)
            sqlite3_bind_double(stmt, 7, snap.memoryUsedPercent)
            self.bindOptionalDouble(stmt, index: 8, value: snap.estimatedWatts)
            self.bindOptionalInt(stmt, index: 9, value: snap.batteryPercent)
            sqlite3_bind_int(stmt, 10, snap.isCharging ? 1 : 0)

            self.bindOptionalDouble(stmt, index: 12, value: snap.network.pingMs)
            self.bindOptionalDouble(stmt, index: 13, value: snap.network.icmpPingMs)
            self.bindOptionalDouble(stmt, index: 14, value: snap.network.udpPingMs)
            self.bindOptionalDouble(stmt, index: 15, value: snap.network.tcpPingMs)
            self.bindOptionalDouble(stmt, index: 16, value: snap.network.gatewayPingMs)
            sqlite3_bind_double(stmt, 17, snap.network.jitterMs)
            sqlite3_bind_int(stmt, 18, snap.network.isLastProbeLost ? 1 : 0)
            sqlite3_bind_int(stmt, 19, snap.network.isUDPLastLost ? 1 : 0)
            sqlite3_bind_int(stmt, 20, snap.network.isGatewayLastProbeLost ? 1 : 0)
            sqlite3_bind_int(stmt, 21, snap.network.route.isVPNActive ? 1 : 0)
            sqlite3_bind_double(stmt, 22, snap.network.downloadBytesPerSec)
            sqlite3_bind_double(stmt, 23, snap.network.uploadBytesPerSec)
            self.bindOptionalDouble(stmt, index: 25, value: snap.gameFPS)
            self.bindOptionalDouble(stmt, index: 26, value: snap.gameVRAMMB)
            self.bindOptionalDouble(stmt, index: 27, value: snap.gameRAMMB)

            self.bindOptionalDouble(stmt, index: 29, value: snap.gameFrameTimeMs)
            sqlite3_bind_int(stmt, 30, Int32(snap.screenMaxFPS))
            sqlite3_bind_int(stmt, 31, snap.isLowPowerMode ? 1 : 0)
            sqlite3_bind_int(stmt, 32, snap.isPiPOverlayActive ? 1 : 0)
            self.bindOptionalDouble(stmt, index: 33, value: snap.batteryTemperature)
            self.bindOptionalBool(stmt, index: 34, value: cp?.externalConnected)
            self.bindOptionalDouble(stmt, index: 35, value: cp?.inputWatts)
            self.bindOptionalDouble(stmt, index: 36, value: cp?.inputVoltageV)
            self.bindOptionalDouble(stmt, index: 37, value: cp?.inputCurrentA)
            self.bindOptionalDouble(stmt, index: 38, value: cp?.batteryWatts)
            self.bindOptionalDouble(stmt, index: 39, value: cp?.batteryVoltageV)
            self.bindOptionalDouble(stmt, index: 40, value: cp?.batteryCurrentA)
            self.bindOptionalDouble(stmt, index: 41, value: cp?.systemLoadWatts)
            self.bindOptionalDouble(stmt, index: 42, value: cp?.adapterEfficiencyLossWatts)
            self.bindOptionalDouble(stmt, index: 43, value: cp?.adapterMaxWatts)
            self.bindOptionalDouble(stmt, index: 44, value: cp?.controllerMaxWatts)
            self.bindOptionalBool(stmt, index: 45, value: cp?.isBypassMode)
            self.bindOptionalBool(stmt, index: 46, value: cp?.isThermallyLimited)
            self.bindOptionalInt(stmt, index: 47, value: cp?.cycleCount)
            sqlite3_bind_int(stmt, 48, snap.network.isICMPLastLost ? 1 : 0)
            sqlite3_bind_int(stmt, 49, snap.network.isTCPLastLost ? 1 : 0)
            self.bindOptionalDouble(stmt, index: 50, value: snap.network.p50Ms)
            self.bindOptionalDouble(stmt, index: 51, value: snap.network.p95Ms)
            self.bindOptionalDouble(stmt, index: 52, value: snap.network.p99Ms)
            sqlite3_bind_double(stmt, 53, snap.network.lossPercent120s)
            self.bindOptionalDouble(stmt, index: 54, value: snap.jetsamLimitRemainingMB)

            snap.thermalState.withCString { thermalPtr in
                snap.network.target.host.withCString { hostPtr in
                    snap.network.route.interfaceKind.withCString { ifacePtr in
                        sqlite3_bind_text(stmt, 11, thermalPtr, -1, nil)
                        sqlite3_bind_text(stmt, 24, hostPtr, -1, nil)
                        sqlite3_bind_text(stmt, 55, ifacePtr, -1, nil)
                        if let gameName = snap.gameName {
                            gameName.withCString { gamePtr in
                                sqlite3_bind_text(stmt, 28, gamePtr, -1, nil)
                                _ = sqlite3_step(stmt)
                            }
                        } else {
                            sqlite3_bind_null(stmt, 28)
                            _ = sqlite3_step(stmt)
                        }
                        sqlite3_reset(stmt)
                        sqlite3_clear_bindings(stmt)
                    }
                }
            }
        }

        self.executePragmaOrSQL("COMMIT;", on: db)

        let now = Date()
        if now.timeIntervalSince(self.lastPruneDate) >= Self.pruneIntervalSeconds {
            self.pruneOlderThan24h(now: now, on: db)
        }
    }

    func getStatus() -> TelemetryLogStatus {
        self.flushNow()
        guard let db = self.openDatabaseIfNeeded() else {
            return TelemetryLogStatus.empty
        }

        let sql = """
            SELECT COUNT(*), MIN(ts), MAX(ts), COALESCE(SUM(is_lost), 0),
                   MAX(cpu_temp), MAX(gpu_temp), MAX(watts)
            FROM telemetry_samples;
            """
        var stmt: OpaquePointer?
        var count = 0
        var oldest: Date?
        var newest: Date?
        var totalDrops = 0
        var maxCPU: Double?
        var maxGPU: Double?
        var maxWatts: Double?

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int64(stmt, 0))
                if sqlite3_column_type(stmt, 1) != SQLITE_NULL {
                    oldest = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
                }
                if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
                    newest = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                }
                totalDrops = Int(sqlite3_column_int64(stmt, 3))
                maxCPU = self.readOptionalDouble(stmt, col: 4)
                maxGPU = self.readOptionalDouble(stmt, col: 5)
                maxWatts = self.readOptionalDouble(stmt, col: 6)
            }
            sqlite3_finalize(stmt)
        }

        return TelemetryLogStatus(
            isRecording: self.isRecordingEnabled,
            sampleCount: count,
            pendingCount: self.pendingBuffer.count,
            oldestTimestamp: oldest,
            newestTimestamp: newest,
            diskSizeBytes: self.calculateDiskSizeBytes(),
            totalDrops: totalDrops,
            maxCPUTemp: maxCPU,
            maxGPUTemp: maxGPU,
            maxWatts: maxWatts,
            databasePath: self.databaseURL.path
        )
    }

    func querySeries(windowSeconds: TimeInterval, maxPoints: Int = 200) -> [TelemetryLogBucket] {
        self.flushNow()
        guard let db = self.openDatabaseIfNeeded() else { return [] }

        let clampedWindow = max(60, min(Self.retentionSeconds, windowSeconds))
        let cutoff = Date().timeIntervalSince1970 - clampedWindow
        let bucketSec = max(1, Int(ceil(clampedWindow / Double(max(1, maxPoints)))))

        let sql = """
            SELECT CAST(ts / ? AS INTEGER) AS bkt,
                   MAX(ts),
                   MAX(cpu_temp),
                   MAX(gpu_temp),
                   AVG(watts),
                   AVG(ram_used_gb),
                   AVG(cpu_pct),
                   MAX(ping_ms),
                   MAX(udp_ms),
                   MAX(gateway_ms),
                   COALESCE(SUM(is_lost), 0),
                   COALESCE(SUM(is_udp_lost), 0),
                   COUNT(*),
                   AVG(game_fps),
                   MIN(game_fps),
                   AVG(game_vram_mb),
                   AVG(game_ram_mb),
                   MAX(game_frame_ms),
                   MAX(battery_temp),
                   AVG(charger_in_w),
                   AVG(battery_net_w),
                   AVG(system_load_w),
                   AVG(charger_loss_w)
            FROM telemetry_samples
            WHERE ts >= ?
            GROUP BY bkt
            ORDER BY bkt ASC;
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Int64(bucketSec))
        sqlite3_bind_double(stmt, 2, cutoff)

        var result: [TelemetryLogBucket] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let bktID = sqlite3_column_int64(stmt, 0)
            let ts = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            result.append(TelemetryLogBucket(
                id: bktID,
                timestamp: ts,
                maxCPUTemp: self.readOptionalDouble(stmt, col: 2),
                maxGPUTemp: self.readOptionalDouble(stmt, col: 3),
                avgWatts: self.readOptionalDouble(stmt, col: 4),
                avgRAMUsedGB: sqlite3_column_double(stmt, 5),
                avgCPUPercent: sqlite3_column_double(stmt, 6),
                maxPingMs: self.readOptionalDouble(stmt, col: 7),
                maxUDPMs: self.readOptionalDouble(stmt, col: 8),
                maxGatewayMs: self.readOptionalDouble(stmt, col: 9),
                dropCount: Int(sqlite3_column_int64(stmt, 10)),
                udpDropCount: Int(sqlite3_column_int64(stmt, 11)),
                sampleCount: Int(sqlite3_column_int64(stmt, 12)),
                avgGameFPS: self.readOptionalDouble(stmt, col: 13),
                minGameFPS: self.readOptionalDouble(stmt, col: 14),
                avgGameVRAMMB: self.readOptionalDouble(stmt, col: 15),
                avgGameRAMMB: self.readOptionalDouble(stmt, col: 16),
                maxGameFrameMs: self.readOptionalDouble(stmt, col: 17),
                maxBatteryTemp: self.readOptionalDouble(stmt, col: 18),
                avgChargerInWatts: self.readOptionalDouble(stmt, col: 19),
                avgBatteryNetWatts: self.readOptionalDouble(stmt, col: 20),
                avgSystemLoadWatts: self.readOptionalDouble(stmt, col: 21),
                avgChargerLossWatts: self.readOptionalDouble(stmt, col: 22)
            ))
        }
        return result
    }

    func exportUnifiedCSVFile(windowSeconds: TimeInterval) -> URL? {
        self.flushNow()
        guard let db = self.openDatabaseIfNeeded() else { return nil }

        let clampedWindow = max(60, min(Self.retentionSeconds, windowSeconds))
        let cutoff = Date().timeIntervalSince1970 - clampedWindow
        let minutes = Int(clampedWindow / 60.0)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftSensors_Telemetria_\(minutes)m.csv")

        let header = "timestamp,cpu_temp_c,gpu_temp_c,peak_temp_c,battery_temp_c,cpu_pct,ram_used_gb,ram_pct,jetsam_rem_mb,watts,battery_pct,is_charging,thermal_state,screen_max_fps,is_low_power,is_pip_active,ping_ms,icmp_ms,udp_ms,tcp_ms,gateway_ms,jitter_ms,p50_ms,p95_ms,p99_ms,loss_pct_120s,is_lost,is_icmp_lost,is_udp_lost,is_tcp_lost,is_gw_lost,is_vpn,net_iface,dl_bps,ul_bps,target_host,game_fps,game_frame_ms,game_vram_mb,game_ram_mb,game_name,charger_ext,charger_in_w,charger_in_v,charger_in_a,battery_net_w,battery_v,battery_a,system_load_w,charger_loss_w,adapter_max_w,controller_max_w,is_bypass,is_charge_thermal_limit,cycle_count\n"
        do {
            try header.write(to: outURL, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }

        guard let fileHandle = try? FileHandle(forWritingTo: outURL) else { return outURL }
        defer { try? fileHandle.close() }
        _ = try? fileHandle.seekToEnd()

        let sql = """
            SELECT ts, cpu_temp, gpu_temp, peak_temp, battery_temp, cpu_pct, ram_used_gb, ram_pct, jetsam_rem_mb,
                   watts, battery_pct, is_charging, thermal_state, screen_max_fps, is_low_power, is_pip_active,
                   ping_ms, icmp_ms, udp_ms, tcp_ms, gateway_ms, jitter_ms, p50_ms, p95_ms, p99_ms, loss_pct_120s,
                   is_lost, is_icmp_lost, is_udp_lost, is_tcp_lost, is_gw_lost, is_vpn, net_iface, dl_bps, ul_bps, target_host,
                   game_fps, game_frame_ms, game_vram_mb, game_ram_mb, game_name,
                   charger_ext, charger_in_w, charger_in_v, charger_in_a,
                   battery_net_w, battery_v, battery_a, system_load_w, charger_loss_w,
                   adapter_max_w, controller_max_w, is_bypass, is_charge_thermal_limit, cycle_count
            FROM telemetry_samples
            WHERE ts >= ?
            ORDER BY ts ASC;
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return outURL
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var chunk = ""
        chunk.reserveCapacity(32_768)

        while sqlite3_step(stmt) == SQLITE_ROW {
            let fields: [String] = [
                iso.string(from: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))),
                self.formatOptionalDouble(stmt, col: 1, decimals: 1),
                self.formatOptionalDouble(stmt, col: 2, decimals: 1),
                self.formatOptionalDouble(stmt, col: 3, decimals: 1),
                self.formatOptionalDouble(stmt, col: 4, decimals: 1),
                String(format: "%.1f", sqlite3_column_double(stmt, 5)),
                String(format: "%.2f", sqlite3_column_double(stmt, 6)),
                String(format: "%.1f", sqlite3_column_double(stmt, 7)),
                self.formatOptionalDouble(stmt, col: 8, decimals: 1),
                self.formatOptionalDouble(stmt, col: 9, decimals: 2),
                self.formatOptionalInt(stmt, col: 10),
                "\(sqlite3_column_int(stmt, 11))",
                self.readText(stmt, col: 12),
                self.formatOptionalInt(stmt, col: 13),
                self.formatOptionalInt(stmt, col: 14),
                self.formatOptionalInt(stmt, col: 15),
                self.formatOptionalDouble(stmt, col: 16, decimals: 2),
                self.formatOptionalDouble(stmt, col: 17, decimals: 2),
                self.formatOptionalDouble(stmt, col: 18, decimals: 2),
                self.formatOptionalDouble(stmt, col: 19, decimals: 2),
                self.formatOptionalDouble(stmt, col: 20, decimals: 2),
                String(format: "%.2f", sqlite3_column_double(stmt, 21)),
                self.formatOptionalDouble(stmt, col: 22, decimals: 1),
                self.formatOptionalDouble(stmt, col: 23, decimals: 1),
                self.formatOptionalDouble(stmt, col: 24, decimals: 1),
                self.formatOptionalDouble(stmt, col: 25, decimals: 2),
                "\(sqlite3_column_int(stmt, 26))",
                self.formatOptionalInt(stmt, col: 27),
                "\(sqlite3_column_int(stmt, 28))",
                self.formatOptionalInt(stmt, col: 29),
                "\(sqlite3_column_int(stmt, 30))",
                "\(sqlite3_column_int(stmt, 31))",
                self.readText(stmt, col: 32).replacingOccurrences(of: ",", with: "_"),
                String(format: "%.0f", sqlite3_column_double(stmt, 33)),
                String(format: "%.0f", sqlite3_column_double(stmt, 34)),
                self.readText(stmt, col: 35).replacingOccurrences(of: ",", with: "_"),
                self.formatOptionalDouble(stmt, col: 36, decimals: 1),
                self.formatOptionalDouble(stmt, col: 37, decimals: 2),
                self.formatOptionalDouble(stmt, col: 38, decimals: 1),
                self.formatOptionalDouble(stmt, col: 39, decimals: 1),
                self.readText(stmt, col: 40).replacingOccurrences(of: ",", with: "_"),
                self.formatOptionalInt(stmt, col: 41),
                self.formatOptionalDouble(stmt, col: 42, decimals: 2),
                self.formatOptionalDouble(stmt, col: 43, decimals: 2),
                self.formatOptionalDouble(stmt, col: 44, decimals: 3),
                self.formatOptionalDouble(stmt, col: 45, decimals: 2),
                self.formatOptionalDouble(stmt, col: 46, decimals: 3),
                self.formatOptionalDouble(stmt, col: 47, decimals: 3),
                self.formatOptionalDouble(stmt, col: 48, decimals: 2),
                self.formatOptionalDouble(stmt, col: 49, decimals: 2),
                self.formatOptionalDouble(stmt, col: 50, decimals: 1),
                self.formatOptionalDouble(stmt, col: 51, decimals: 1),
                self.formatOptionalInt(stmt, col: 52),
                self.formatOptionalInt(stmt, col: 53),
                self.formatOptionalInt(stmt, col: 54),
            ]
            chunk.append(fields.joined(separator: ","))
            chunk.append("\n")

            if chunk.utf8.count >= 16_384 {
                if let data = chunk.data(using: .utf8) {
                    try? fileHandle.write(contentsOf: data)
                }
                chunk.removeAll(keepingCapacity: true)
            }
        }

        if !chunk.isEmpty, let data = chunk.data(using: .utf8) {
            try? fileHandle.write(contentsOf: data)
        }

        return outURL
    }

    /// Exports a clean, compacted standalone `.sqlite` copy via `VACUUM INTO`
    /// (lossless typed binary for SQL, Python, or AI cross-analysis).
    func exportSQLiteSnapshotFile() -> URL? {
        self.flushNow()
        guard let db = self.openDatabaseIfNeeded() else { return nil }
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArkDieHuD_Telemetria_24h.sqlite")
        try? FileManager.default.removeItem(at: outURL)

        var stmt: OpaquePointer?
        var vacuumOK = false
        if sqlite3_prepare_v2(db, "VACUUM INTO ?;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            outURL.path.withCString { pathPtr in
                sqlite3_bind_text(stmt, 1, pathPtr, -1, nil)
                vacuumOK = (sqlite3_step(stmt) == SQLITE_DONE)
            }
            sqlite3_finalize(stmt)
        }

        if vacuumOK, FileManager.default.fileExists(atPath: outURL.path) {
            return outURL
        }

        // Fallback: flush WAL checkpoint and copy the live database file.
        self.executePragmaOrSQL("PRAGMA wal_checkpoint(TRUNCATE);", on: db)
        try? FileManager.default.removeItem(at: outURL)
        do {
            try FileManager.default.copyItem(at: self.databaseURL, to: outURL)
            return outURL
        } catch {
            return nil
        }
    }

    func clearAllLogs() {
        self.pendingBuffer.removeAll()
        guard let db = self.openDatabaseIfNeeded() else { return }
        self.executePragmaOrSQL("DELETE FROM telemetry_samples;", on: db)
        self.executePragmaOrSQL("PRAGMA wal_checkpoint(TRUNCATE);", on: db)
        self.executePragmaOrSQL("VACUUM;", on: db)
        self.lastPruneDate = Date()
    }

    nonisolated static func fallbackEmptyCSVURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftSensors_Telemetria_vazia.csv")
        try? "timestamp\n".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - SQLite Internals

    private func openDatabaseIfNeeded() -> OpaquePointer? {
        if let db { return db }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(self.databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }

        self.executePragmaOrSQL("PRAGMA journal_mode=WAL;", on: handle)
        self.executePragmaOrSQL("PRAGMA synchronous=NORMAL;", on: handle)
        self.executePragmaOrSQL("PRAGMA auto_vacuum=INCREMENTAL;", on: handle)
        self.executePragmaOrSQL("PRAGMA busy_timeout=2000;", on: handle)

        let schemaSQL = """
            CREATE TABLE IF NOT EXISTS telemetry_samples (
                ts REAL PRIMARY KEY,
                cpu_temp REAL,
                gpu_temp REAL,
                peak_temp REAL,
                cpu_pct REAL NOT NULL,
                ram_used_gb REAL NOT NULL,
                ram_pct REAL NOT NULL,
                watts REAL,
                battery_pct INTEGER,
                is_charging INTEGER NOT NULL,
                thermal_state TEXT NOT NULL,
                ping_ms REAL,
                icmp_ms REAL,
                udp_ms REAL,
                tcp_ms REAL,
                gateway_ms REAL,
                jitter_ms REAL NOT NULL,
                is_lost INTEGER NOT NULL,
                is_udp_lost INTEGER NOT NULL,
                is_gw_lost INTEGER NOT NULL,
                is_vpn INTEGER NOT NULL,
                dl_bps REAL NOT NULL,
                ul_bps REAL NOT NULL,
                target_host TEXT NOT NULL,
                game_fps REAL,
                game_vram_mb REAL,
                game_ram_mb REAL,
                game_name TEXT,
                game_frame_ms REAL,
                screen_max_fps INTEGER,
                is_low_power INTEGER,
                is_pip_active INTEGER,
                battery_temp REAL,
                charger_ext INTEGER,
                charger_in_w REAL,
                charger_in_v REAL,
                charger_in_a REAL,
                battery_net_w REAL,
                battery_v REAL,
                battery_a REAL,
                system_load_w REAL,
                charger_loss_w REAL,
                adapter_max_w REAL,
                controller_max_w REAL,
                is_bypass INTEGER,
                is_charge_thermal_limit INTEGER,
                cycle_count INTEGER,
                is_icmp_lost INTEGER,
                is_tcp_lost INTEGER,
                p50_ms REAL,
                p95_ms REAL,
                p99_ms REAL,
                loss_pct_120s REAL,
                jetsam_rem_mb REAL,
                net_iface TEXT
            );
            """
        self.executePragmaOrSQL(schemaSQL, on: handle)
        let migrations = [
            "game_fps REAL",
            "game_vram_mb REAL",
            "game_ram_mb REAL",
            "game_name TEXT",
            "game_frame_ms REAL",
            "screen_max_fps INTEGER",
            "is_low_power INTEGER",
            "is_pip_active INTEGER",
            "battery_temp REAL",
            "charger_ext INTEGER",
            "charger_in_w REAL",
            "charger_in_v REAL",
            "charger_in_a REAL",
            "battery_net_w REAL",
            "battery_v REAL",
            "battery_a REAL",
            "system_load_w REAL",
            "charger_loss_w REAL",
            "adapter_max_w REAL",
            "controller_max_w REAL",
            "is_bypass INTEGER",
            "is_charge_thermal_limit INTEGER",
            "cycle_count INTEGER",
            "is_icmp_lost INTEGER",
            "is_tcp_lost INTEGER",
            "p50_ms REAL",
            "p95_ms REAL",
            "p99_ms REAL",
            "loss_pct_120s REAL",
            "jetsam_rem_mb REAL",
            "net_iface TEXT",
        ]
        for colSpec in migrations {
            self.executePragmaOrSQL("ALTER TABLE telemetry_samples ADD COLUMN \(colSpec);", on: handle)
        }
        self.db = handle
        return handle
    }

    private func pruneOlderThan24h(now: Date, on db: OpaquePointer) {
        let cutoff = now.timeIntervalSince1970 - Self.retentionSeconds
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM telemetry_samples WHERE ts < ?;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_double(stmt, 1, cutoff)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        self.executePragmaOrSQL("PRAGMA incremental_vacuum(64);", on: db)
        self.executePragmaOrSQL("PRAGMA wal_checkpoint(PASSIVE);", on: db)
        self.lastPruneDate = now
    }

    private func executePragmaOrSQL(_ sql: String, on db: OpaquePointer) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer, index: Int32, value: Double?) {
        if let value, value.isFinite {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer, index: Int32, value: Int?) {
        if let value {
            sqlite3_bind_int(stmt, index, Int32(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalBool(_ stmt: OpaquePointer, index: Int32, value: Bool?) {
        if let value {
            sqlite3_bind_int(stmt, index, value ? 1 : 0)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func readOptionalDouble(_ stmt: OpaquePointer, col: Int32) -> Double? {
        sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, col)
    }

    private func formatOptionalDouble(_ stmt: OpaquePointer, col: Int32, decimals: Int) -> String {
        guard let value = self.readOptionalDouble(stmt, col: col) else { return "" }
        return String(format: "%.\(decimals)f", value)
    }

    private func formatOptionalInt(_ stmt: OpaquePointer, col: Int32) -> String {
        sqlite3_column_type(stmt, col) == SQLITE_NULL ? "" : "\(sqlite3_column_int(stmt, col))"
    }

    private func readText(_ stmt: OpaquePointer, col: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: cStr)
    }

    private func calculateDiskSizeBytes() -> Int64 {
        let paths = [
            self.databaseURL.path,
            self.databaseURL.path + "-wal",
            self.databaseURL.path + "-shm",
        ]
        var total: Int64 = 0
        for path in paths {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let size = attrs[.size] as? NSNumber {
                total += size.int64Value
            }
        }
        return total
    }
}
