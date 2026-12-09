// GERADO por scripts/gen-policy.mjs a partir de shared/policy.json. NAO EDITAR A MAO.
import type { VolumePolicy } from "@shared/types";

export const POLICY: VolumePolicy = {
  "version": 1,
  "volumeCeilingPercent": 40,
  "defaultVolumePercent": 22,
  "duckDepthPercent": 28,
  "duckAttackMs": 160,
  "duckReleaseMs": 600,
  "fadeInMs": 1000,
  "fadeOutMs": 900,
  "silenceRampMs": 60,
  "sessionReminderMinutes": 50,
  "limiter": {
    "thresholdDb": -10,
    "kneeDb": 6,
    "ratio": 12,
    "attackMs": 3,
    "releaseMs": 250
  }
};
