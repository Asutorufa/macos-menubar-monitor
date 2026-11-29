import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("Assertion failed: \(message)\n", stderr)
        exit(1)
    }
}

// 1. Default settings disable Antigravity.
let defaultSettings = AppSettings()
expect(defaultSettings.antigravityEnabled == false, "antigravityEnabled should default to false")
expect(defaultSettings.selectedMetric == .codex, "default selectedMetric should be .codex")

// 2. Legacy JSON without antigravityEnabled defaults to disabled and falls back from antigravity metric.
let legacyJSON = """
{
  "statusMetricID": "antigravity",
  "codexRefreshInterval": 300
}
""".data(using: .utf8)!
let legacyDecoded = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
expect(legacyDecoded.antigravityEnabled == false, "missing antigravityEnabled should decode as false")
expect(legacyDecoded.selectedMetric == .codex, "selectedMetric should fall back to .codex when Antigravity is disabled")

// 3. Explicit opt-in preserves antigravityEnabled and selectedMetric.
let optInJSON = """
{
  "antigravityEnabled": true,
  "statusMetricID": "antigravity"
}
""".data(using: .utf8)!
let optInDecoded = try JSONDecoder().decode(AppSettings.self, from: optInJSON)
expect(optInDecoded.antigravityEnabled == true, "explicit antigravityEnabled should decode as true")
expect(optInDecoded.selectedMetric == .antigravity, "selectedMetric should allow .antigravity when enabled")

print("Settings decoding: all checks passed")
