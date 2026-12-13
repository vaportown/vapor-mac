// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Synthetic v1 output from the local Health store and host serializer.
/// Both the offscreen journey and the decoder tests exercise the same report.
enum LocalHealthExample {
    static let data = Data(#"""
    {
      "development": {
        "at_secs": 1700000000,
        "comparisons": [],
        "current": {
          "account_changes": {
            "authentication_ms": {"count": 1, "max": 400, "mean": 400, "min": 400, "p50": 400, "p95": 400},
            "check_ms": {"count": 1, "max": 7, "mean": 7, "min": 7, "p50": 7, "p95": 7},
            "failed": 0,
            "failed_ms": {"count": 0, "max": null, "mean": null, "min": null, "p50": null, "p95": null},
            "failure": {"denominator": 1, "numerator": 0, "percent": 0},
            "refused": 0,
            "unconfirmed": 0,
            "verification_ms": {"count": 1, "max": 125, "mean": 125, "min": 125, "p50": 125, "p95": 125},
            "verified": 1,
            "verified_ms": {"count": 1, "max": 532, "mean": 532, "min": 532, "p50": 532, "p95": 532},
            "wrong_account": 0
          },
          "approvals": {
            "answered": 1,
            "approved": 1,
            "auto": 2,
            "autonomy": {"denominator": 2, "numerator": 1, "percent": 50},
            "causes": {"judge_timeout": 1},
            "declined": 0,
            "failed": 1,
            "off": 0,
            "person_ms": {"count": 1, "max": 1500, "mean": 1500, "min": 1500, "p50": 1500, "p95": 1500},
            "reached_person": 1,
            "review": 0,
            "review_ms": {"count": 2, "max": 5000, "mean": 2511, "min": 22, "p50": 22, "p95": 5000},
            "reviewing": 0,
            "technical_failure": {"denominator": 2, "numerator": 1, "percent": 50},
            "waiting": 0,
            "withdrawn": 0
          },
          "build": "0.7.24@local",
          "dispatches": {
            "admission_ms": {"count": 1, "max": 20, "mean": 20, "min": 20, "p50": 20, "p95": 20},
            "attached": 0,
            "client_to_host_ms": {"count": 1, "max": 90, "mean": 90, "min": 90, "p50": 90, "p95": 90},
            "failed": 0,
            "failure": {"denominator": 1, "numerator": 0, "percent": 0},
            "first_model_output_lower_ms": {"count": 1, "max": 513, "mean": 513, "min": 513, "p50": 513, "p95": 513},
            "first_model_output_upper_ms": {"count": 1, "max": 1462, "mean": 1462, "min": 1462, "p50": 1462, "p95": 1462},
            "output": 1,
            "pane_ms": {"count": 1, "max": 300, "mean": 300, "min": 300, "p50": 300, "p95": 300},
            "rejected": 0,
            "submit_to_output_lower_ms": {"count": 1, "max": 603, "mean": 603, "min": 603, "p50": 603, "p95": 603},
            "submit_to_output_upper_ms": {"count": 1, "max": 1552, "mean": 1552, "min": 1552, "p50": 1552, "p95": 1552},
            "unconfirmed": 0,
            "wrapper_ms": {"count": 1, "max": 280, "mean": 280, "min": 280, "p50": 280, "p95": 280}
          },
          "fuel": {
            "coverage": {"denominator": 12800, "numerator": 12800, "percent": 100},
            "system_microfuel": 500,
            "system_share_of_classified": {"denominator": 12800, "numerator": 500, "percent": 3.90625},
            "unknown_microfuel": 0,
            "user_microfuel": 12300
          },
          "newest_at_secs": 1700000000,
          "observations": 9,
          "oldest_at_secs": 1700000000,
          "output": {
            "effective_api_tokens_per_second": {"count": 0, "max": null, "mean": null, "min": null, "p50": null, "p95": null},
            "first_token_ms": {"count": 1, "max": 213, "mean": 213, "min": 213, "p50": 213, "p95": 213},
            "generation_ms": 0,
            "output_tokens": 0,
            "tokens_per_second": {"count": 0, "max": null, "mean": null, "min": null, "p50": null, "p95": null},
            "unusable": 0
          },
          "switches": {
            "admission_ms": {"count": 1, "max": 285, "mean": 285, "min": 285, "p50": 285, "p95": 285},
            "attempts": {"count": 1, "max": 1, "mean": 1, "min": 1, "p50": 1, "p95": 1},
            "continued": 1,
            "continued_ms": {"count": 1, "max": 385, "mean": 385, "min": 385, "p50": 385, "p95": 385},
            "exhausted": 0,
            "failed": 0,
            "failed_ms": {"count": 0, "max": null, "mean": null, "min": null, "p50": null, "p95": null},
            "failure": {"denominator": 1, "numerator": 0, "percent": 0},
            "preparation_ms": {"count": 1, "max": 96, "mean": 96, "min": 96, "p50": 96, "p95": 96},
            "selection_ms": {"count": 1, "max": 4, "mean": 4, "min": 4, "p50": 4, "p95": 4},
            "unconfirmed": 0,
            "withdrawn": 0
          },
          "work": {
            "model_ms": 23300,
            "model_share": {"denominator": 29624, "numerator": 23300, "percent": 78.65244396435322},
            "tool_ms": 5000,
            "tool_share": {"denominator": 29624, "numerator": 5000, "percent": 16.87820685930327},
            "unknown_ms": 1324
          }
        },
        "enabled": true,
        "max_observations": 8192,
        "other_build_observations": 0,
        "previous": null,
        "retention_secs": 604800
      },
      "host": {
        "cpu_busy_basis_points": 3321,
        "cpu_temperature_millicelsius": null,
        "input_idle_seconds": null,
        "interval_ms": 1000,
        "memory_available_bytes": 17179869184,
        "memory_free_bytes": null,
        "memory_total_bytes": 34359738368,
        "network": null,
        "observed_at_unix_ms": 1700000000000,
        "power": {"battery_percent": null, "charging": null, "charging_milliwatts": null, "external_power": null},
        "root_filesystem": null,
        "thermal_pressure": null,
        "vapor_data_filesystem": null,
        "version": 1
      },
      "version": 1
    }
    """#.utf8)
}
