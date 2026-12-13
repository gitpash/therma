import Foundation
import ThermaCore

// thermad — root fan-control helper. Usage:
//   thermad [--socket PATH] [--mode 0666] [--watchdog SECONDS] [--dry-run] [--self-test] [--version]
// --dry-run uses an in-memory fake SMC (no hardware access, no root needed) and prints every write.
// --self-test (root, run it yourself) briefly forces each fan, verifies readback, always restores auto, prints PASS/FAIL.

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)
setvbuf(stderr, nil, _IOLBF, 0)

var socketPath = HelperProtocol.defaultSocketPath
var mode: mode_t = 0o666
var watchdog: TimeInterval = 6
var dryRun = false
var selfTest = false

var args = CommandLine.arguments.dropFirst().makeIterator()
while let a = args.next() {
    switch a {
    case "--socket":
        guard let v = args.next(), !v.isEmpty else {
            fputs("thermad: --socket requires a path\n", stderr)
            exit(64)
        }
        socketPath = v
    case "--mode":
        guard let raw = args.next(), let v = mode_t(raw, radix: 8), v <= 0o777 else {
            fputs("thermad: --mode requires an octal permission (e.g. 0666)\n", stderr)
            exit(64)
        }
        mode = v
    case "--watchdog":
        guard let raw = args.next(), let v = Double(raw), v.isFinite, v > 0 else {
            fputs("thermad: --watchdog requires a positive finite number of seconds\n", stderr)
            exit(64)
        }
        watchdog = v
    case "--dry-run": dryRun = true
    case "--self-test": selfTest = true
    case "--version":
        print("thermad \(ThermaVersion.current)")
        exit(0)
    case "-h", "--help":
        print("""
            usage: thermad [--socket PATH] [--mode OCTAL] [--watchdog SECONDS] [--dry-run] [--self-test] [--version]
              --dry-run    use an in-memory fake SMC (no hardware, no root)
              --self-test  needs root; briefly forces each fan (~4 s), verifies readback and that the fan moves,
                           always restores automatic mode, and prints a PASS/FAIL report for a GitHub issue.
                           Quit the Therma app first. Combine with --dry-run to see the output without hardware.
              --version    print the build version
            """)
        exit(0)
    default:
        fputs("thermad: unknown argument \(a)\n", stderr)
        exit(64)
    }
}

nonisolated func log(_ s: String) { print("thermad: \(s)") }

let writer: SMCWriter
if dryRun {
    writer = InMemorySMCWriter()
    log("DRY RUN: using in-memory fake SMC (2 fans, 2317..6800)")
} else {
    if geteuid() != 0 { log("warning: not running as root; SMC writes will fail") }
    do { writer = try RealSMCWriter() } catch {
        fputs("thermad: cannot open AppleSMC: \(error)\n", stderr)
        exit(1)
    }
}

if selfTest {
    if !dryRun && geteuid() != 0 {
        fputs("thermad: --self-test needs root: sudo thermad --self-test\n", stderr)
        exit(77)
    }
    // Never be interrupted while fans are forced: the restore step below must run.
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let header = "Therma self-test: thermad \(ThermaVersion.current), \(SystemMaintenance.hardwareModel()), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)\(dryRun ? " (DRY RUN, fake SMC)" : "")"
    let result = SelfTest(writer: writer, header: header).run()
    print(result.render())
    exit(result.passed ? 0 : 1)
}

let controller = FanController(writer: writer, watchdogTimeout: watchdog, log: log)
let server = HelperServer(path: socketPath, mode: mode, controller: controller, log: log)

// Restore auto on startup (a previous instance may have died while forcing).
if !controller.forceAutoUnconditionally() { log("warning: startup restore-to-auto failed") }

do { try server.start() } catch {
    fputs("thermad: cannot start server: \(error)\n", stderr)
    exit(1)
}
log("listening on \(socketPath) (mode \(String(mode, radix: 8)), watchdog \(watchdog)s)")

nonisolated func shutdown(_ sig: Int32) {
    log("signal \(sig): restoring auto and exiting")
    server.stop()
    controller.shutdown()
    exit(0)
}
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let sources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { @Sendable in shutdown(sig) }
    s.resume()
    return s
}
withExtendedLifetime(sources) {
    dispatchMain()
}
