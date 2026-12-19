import CUAStreamCore
import Foundation

let bundleID = "io.github.openskydive.cuastream"

/// `cuastream doctor`: TCC preflight + positive controls run INSIDE CUAStream.app
/// (the identity the grants attach to), signing-requirement stability, cua presence.
/// Exit 0 all green · 6 a TCC grant is missing/failing · 2 any other failure.
func cmdDoctor(_ a: [String]) -> Never {
    let json = a.contains("--json")
    var report: [String: Any] = [:]
    var problems: [String] = []
    var tccMissing: [String] = []
    var warnings: [String] = []

    // 1. App + signing identity.
    let app = Env.app
    report["app"] = app ?? NSNull()
    if let app {
        let req = run("/usr/bin/codesign", ["-d", "-r-", app], timeout: 20)
        let text = req.stdout + "\n" + req.stderr
        let designated = text.split(separator: "\n").first { $0.contains("designated =>") }.map(String.init) ?? ""
        // Stable = identifier + a certificate team (any team), not a cdhash. An ad-hoc build
        // (SIGN_ID=-) works, but its TCC grants have to be re-granted after every rebuild.
        let stable = designated.contains("identifier \"\(bundleID)\"") && designated.contains("subject.OU")
            && !designated.contains("cdhash")
        let verify = run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app], timeout: 30)
        let info = run("/usr/bin/codesign", ["-dv", app], timeout: 20)
        let authority = (info.stdout + "\n" + info.stderr).split(separator: "\n").first { $0.hasPrefix("Authority=") }.map(String.init) ?? ""
        report["signing"] = ["designated_requirement": designated.trimmingCharacters(in: .whitespaces),
                             "stable_identity": stable, "verify_ok": verify.code == 0,
                             "verify_error": verify.code == 0 ? NSNull() : verify.stderr as Any,
                             "authority": authority]
        if !stable { warnings.append("signing: designated requirement is not identifier+team (ad-hoc or unknown identity) — TCC grants must be re-granted after every rebuild; sign with SIGN_ID=\"<your identity>\" for stable grants") }
        if verify.code != 0 { problems.append("signing: codesign --verify failed") }
    } else {
        problems.append("CUAStream.app not found (set CUASTREAM_APP or `make install`)")
    }

    // 2. cua + cliclick presence.
    let cuaOK = FileManager.default.isExecutableFile(atPath: Env.cua) && run(Env.cua, ["--help"], timeout: 10).code == 0
    report["cua"] = ["path": Env.cua, "ok": cuaOK, "compat_shim": Env.cuaIsCompat]
    report["cliclick"] = ["path": (Env.cliclick as Any?) ?? NSNull(), "ok": Env.cliclick != nil]
    if !cuaOK { problems.append("cua CLI missing or failing at \(Env.cua)") }
    if cuaOK && Env.cuaIsCompat { warnings.append("using the bundled cua-compat shim (no scroll, no AX tree, global clicks only); set CUASTREAM_CUA to a full cua CLI to lift that") }
    if Env.cliclick == nil { problems.append("cliclick not found") }

    // 3. TCC preflight + positive controls inside the app's own identity.
    if let app {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("cuastream-doctor-\(getpid()).json")
        try? FileManager.default.removeItem(at: out)
        let o = run("/usr/bin/open", ["-W", "-n", "-g", "-a", app, "--args", "doctor", "--out", out.path], timeout: 40)
        if let d = try? Data(contentsOf: out), let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            report["daemon"] = r
            let screen = r["screen_capture_preflight"] as? Bool ?? false
            let ax = r["accessibility_trusted"] as? Bool ?? false
            if !screen { tccMissing.append("screen_recording") }
            if !ax { tccMissing.append("accessibility") }
            if screen, let p = r["capture_probe"] as? [String: Any], (p["ok"] as? Bool) != true {
                tccMissing.append("screen_recording (preflight says granted but the 1 s capture positive control failed)")
            }
            if ax, let t = r["tap_selftest"] as? [String: Any], (t["ok"] as? Bool) != true {
                tccMissing.append("accessibility (preflight says trusted but the tap self-test did not fire STOP)")
            }
            if ax, (r["tap_passthrough"] as? [String: Any])?["ok"] as? Bool != true {
                problems.append("tap pass-through control failed: a foreign event that fired TAKEOVER was not delivered downstream (\((r["tap_passthrough"] as? [String: Any]) ?? [:]))")
            }
            if (r["bundle_id"] as? String) != bundleID { problems.append("daemon reported bundle id \(r["bundle_id"] ?? "?")") }
        } else {
            problems.append("daemon doctor produced no report (open exit \(o.code): \(o.stderr)) — GUI session required")
        }
        try? FileManager.default.removeItem(at: out)
    }

    var fixes: [String] = []
    if let app {
        if tccMissing.contains(where: { $0.hasPrefix("screen_recording") }) {
            fixes.append("System Settings → Privacy & Security → Screen & System Audio Recording → add \(app) and enable it "
                         + "(x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture)")
        }
        if tccMissing.contains(where: { $0.hasPrefix("accessibility") }) {
            fixes.append("System Settings → Privacy & Security → Accessibility → add \(app) and enable it "
                         + "(x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility)")
        }
    }

    let code: Int32 = !tccMissing.isEmpty ? Exit.tcc : (problems.isEmpty ? Exit.ok : Exit.usage)
    report["tcc_missing"] = tccMissing
    report["problems"] = problems
    report["warnings"] = warnings
    report["fix"] = fixes
    report["green"] = code == Exit.ok
    report["exit"] = Int(code)

    if json {
        emit(report)
    } else {
        let d = report["daemon"] as? [String: Any]
        let s = report["signing"] as? [String: Any]
        func mark(_ b: Bool) -> String { b ? "OK  " : "FAIL" }
        print("cuastream doctor")
        print("  app            \(app ?? "NOT FOUND")")
        print("  bundle id      \(d?["bundle_id"] ?? "?")")
        print("  [\((s?["stable_identity"] as? Bool) == true ? "OK  " : "WARN")] signing    \(s?["designated_requirement"] ?? "?")")
        print("  [\(mark((s?["verify_ok"] as? Bool) ?? false))] codesign --verify --deep --strict")
        print("  [\(mark(cuaOK))] cua        \(Env.cua)\(Env.cuaIsCompat ? " (bundled cua-compat shim)" : "")")
        print("  [\(mark(Env.cliclick != nil))] cliclick   \(Env.cliclick ?? "missing")")
        if let d {
            print("  [\(mark((d["screen_capture_preflight"] as? Bool) ?? false))] Screen Recording preflight (CUAStream.app identity)")
            print("  [\(mark((d["accessibility_trusted"] as? Bool) ?? false))] Accessibility trusted (CUAStream.app identity)")
            let p = d["capture_probe"] as? [String: Any] ?? [:]
            let t = d["tap_selftest"] as? [String: Any] ?? [:]
            print("  [\(mark((p["ok"] as? Bool) ?? false))] positive control: 1 s capture \(p["ran"] as? Bool == true ? "frames=\(p["frames"] ?? 0) variance=\(p["luma_variance"] ?? 0)" : "(skipped: \(p["skipped"] ?? "?"))")")
            print("  [\(mark((t["ok"] as? Bool) ?? false))] positive control: tap self-test Esc×2 \(t["ran"] as? Bool == true ? "fired=\(t["fired"] ?? "nil")" : "(skipped: \(t["skipped"] ?? "?"))")")
            let pt = d["tap_passthrough"] as? [String: Any] ?? [:]
            print("  [\(mark((pt["ok"] as? Bool) ?? false))] positive control: foreign input passes the tap on TAKEOVER \(pt["ran"] as? Bool == true ? "fired=\(pt["fired"] ?? "nil") delivered=\(pt["delivered_downstream"] ?? 0)" : "(skipped: \(pt["skipped"] ?? "?"))")")
            if (d["secure_input_active"] as? Bool) == true { print("  [WARN] secure input is active — guard would report guard_degraded: secure_input") }
        }
        for p in problems { print("  problem: \(p)") }
        for w in warnings { print("  warning: \(w)") }
        if !tccMissing.isEmpty { print("  missing grants: \(tccMissing.joined(separator: ", "))") }
        for f in fixes { print("  fix: \(f)") }
        print(code == Exit.ok ? "GREEN" : "NOT GREEN (exit \(code))")
    }
    exit(code)
}
