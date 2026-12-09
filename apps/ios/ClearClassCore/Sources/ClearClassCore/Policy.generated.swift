// GERADO por scripts/gen-policy.mjs a partir de shared/policy.json. NAO EDITAR A MAO.
public struct LimiterPolicy: Sendable {
    public let thresholdDb: Double
    public let kneeDb: Double
    public let ratio: Double
    public let attackMs: Double
    public let releaseMs: Double
}

public enum Policy {
    public static let version = 1
    public static let volumeCeilingPercent = 40.0
    public static let defaultVolumePercent = 22.0
    public static let duckDepthPercent = 35.0
    public static let duckAttackMs = 150.0
    public static let duckReleaseMs = 350.0
    public static let fadeInMs = 1000.0
    public static let fadeOutMs = 900.0
    public static let silenceRampMs = 60.0
    public static let sessionReminderMinutes = 50.0

    public static let limiter = LimiterPolicy(
        thresholdDb: -10.0,
        kneeDb: 6.0,
        ratio: 12.0,
        attackMs: 3.0,
        releaseMs: 250.0
    )

    /// Ganho linear (0..1) para uma percentagem de volume, com teto aplicado.
    public static func linearGain(percent: Double) -> Double {
        let clamped = min(max(percent, 0), volumeCeilingPercent)
        return clamped / 100.0
    }
}
