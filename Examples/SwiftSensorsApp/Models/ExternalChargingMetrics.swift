import Foundation

/// Live USB-C / wireless charger & battery power telemetry bridged from
/// `AppleSmartBattery` (`DiagnosticsService`) via the `:8787` web server.
struct ExternalChargingMetrics: Codable, Sendable, Equatable {
    let externalConnected: Bool
    let isCharging: Bool
    let adapterMaxWatts: Double?
    let controllerMaxWatts: Double?
    let adapterVoltageV: Double?
    let adapterMaxCurrentA: Double?
    let adapterDescription: String?
    let isWireless: Bool?
    let inputWatts: Double?
    let inputVoltageV: Double?
    let inputCurrentA: Double?
    let adapterEfficiencyLossWatts: Double?
    let batteryWatts: Double?
    let batteryVoltageV: Double?
    let batteryCurrentA: Double?
    let systemLoadWatts: Double?
    let cycleCount: Int?
    let isBypassMode: Bool?
    let isThermallyLimited: Bool?
    let slowChargingReason: Int?
    let notChargingReason: Int?
    let updatedAt: Date
}

/// Actor holding the most recent charger/battery telemetry reading, automatically
/// expiring stale entries once the host bridge stops streaming.
actor ExternalChargingStore {
    static let shared = ExternalChargingStore()
    static let staleTimeoutSeconds: TimeInterval = 15.0

    private var latest: ExternalChargingMetrics?

    private init() {}

    func update(_ metrics: ExternalChargingMetrics) {
        self.latest = metrics
    }

    func current(now: Date = Date()) -> ExternalChargingMetrics? {
        guard let latest else { return nil }
        guard now.timeIntervalSince(latest.updatedAt) <= Self.staleTimeoutSeconds else {
            self.latest = nil
            return nil
        }
        return latest
    }
}
