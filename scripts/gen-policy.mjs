#!/usr/bin/env node
/**
 * Gera o código de política (TS + Swift) a partir de shared/policy.json.
 * Uma só fonte de verdade: desktop e iOS não podem divergir no volume seguro.
 */
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const raw = JSON.parse(readFileSync(resolve(root, "shared/policy.json"), "utf8"));
// $comment é documentação do JSON: não faz parte do contrato gerado.
const { $comment: _comment, ...policy } = raw;
const header = (comment) =>
  `${comment} GERADO por scripts/gen-policy.mjs a partir de shared/policy.json. NAO EDITAR A MAO.\n`;

const tsPath = resolve(root, "apps/desktop/src/generated/policy.ts");
mkdirSync(dirname(tsPath), { recursive: true });
writeFileSync(
  tsPath,
  `${header("//")}import type { VolumePolicy } from "@shared/types";

export const POLICY: VolumePolicy = ${JSON.stringify(policy, null, 2)};
`
);

const swiftPath = resolve(root, "apps/ios/ClearClassCore/Sources/ClearClassCore/Policy.generated.swift");
mkdirSync(dirname(swiftPath), { recursive: true });
const l = policy.limiter;
writeFileSync(
  swiftPath,
  `${header("//")}public struct LimiterPolicy: Sendable {
    public let thresholdDb: Double
    public let kneeDb: Double
    public let ratio: Double
    public let attackMs: Double
    public let releaseMs: Double
}

public enum Policy {
    public static let version = ${policy.version}
    public static let volumeCeilingPercent = ${policy.volumeCeilingPercent}.0
    public static let defaultVolumePercent = ${policy.defaultVolumePercent}.0
    public static let duckDepthPercent = ${policy.duckDepthPercent}.0
    public static let duckAttackMs = ${policy.duckAttackMs}.0
    public static let duckReleaseMs = ${policy.duckReleaseMs}.0
    public static let fadeInMs = ${policy.fadeInMs}.0
    public static let fadeOutMs = ${policy.fadeOutMs}.0
    public static let silenceRampMs = ${policy.silenceRampMs}.0
    public static let sessionReminderMinutes = ${policy.sessionReminderMinutes}.0

    public static let limiter = LimiterPolicy(
        thresholdDb: ${l.thresholdDb}.0,
        kneeDb: ${l.kneeDb}.0,
        ratio: ${l.ratio}.0,
        attackMs: ${l.attackMs}.0,
        releaseMs: ${l.releaseMs}.0
    )

    /// Ganho linear (0..1) para uma percentagem de volume, com teto aplicado.
    public static func linearGain(percent: Double) -> Double {
        let clamped = min(max(percent, 0), volumeCeilingPercent)
        return clamped / 100.0
    }
}
`
);

console.log("policy.ts ->", tsPath);
console.log("Policy.generated.swift ->", swiftPath);
