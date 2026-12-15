import Foundation
import XCTest
@testable import RamSqueezeCore

final class CoreTests: XCTestCase {
    func testModeLevelParsing() {
        XCTAssertEqual(ModeLevel.parse("light"), .soft)
        XCTAssertEqual(ModeLevel.parse("soft"), .soft)
        XCTAssertEqual(ModeLevel.parse("deep"), .hard)
        XCTAssertEqual(ModeLevel.parse("HARD"), .hard)
        XCTAssertEqual(ModeLevel.parse("extra-hard"), .extraHard)
        XCTAssertEqual(ModeLevel.parse("extra-hard-squeeze"), .extraHardSqueeze)
        XCTAssertEqual(ModeLevel.parse("squeeze"), .extraHardSqueeze)
        XCTAssertEqual(ModeLevel.parse("max"), .extraHardSqueeze)
        XCTAssertEqual(ModeLevel.parse("headless"), .headless)
        XCTAssertEqual(ModeLevel.parse("ssh"), .headless)
        XCTAssertNil(ModeLevel.parse("invalid-level"))
    }

    func testRecommendedWiredLimitMB() {
        XCTAssertEqual(Targets.recommendedWiredLimitMB(totalMB: 8192, level: .hard), 6400)
        XCTAssertEqual(Targets.recommendedWiredLimitMB(totalMB: 8192, level: .extraHard), 6912)
        XCTAssertEqual(Targets.recommendedWiredLimitMB(totalMB: 8192, level: .extraHardSqueeze), 7168)
        XCTAssertEqual(Targets.recommendedWiredLimitMB(totalMB: 8192, level: .headless), 7296)

        XCTAssertEqual(Targets.recommendedWiredLimitMB(totalMB: 16384, level: .hard), 14592)
        XCTAssertEqual(Targets.recommendedWiredLimitMB(totalMB: 16384, level: .headless), 15488)

        XCTAssertEqual(Targets.recommendedWiredLimitMB(totalMB: 36864, level: .headless), 35968)
    }

    func testParseHHMMAndNextOccurrence() {
        XCTAssertEqual(NightJobController.parseHHMM("02:00")?.hour, 2)
        XCTAssertEqual(NightJobController.parseHHMM("02:00")?.minute, 0)
        XCTAssertEqual(NightJobController.parseHHMM("23:59")?.hour, 23)
        XCTAssertNil(NightJobController.parseHHMM("24:00"))
        XCTAssertNil(NightJobController.parseHHMM("12:60"))
        XCTAssertNil(NightJobController.parseHHMM("bad"))

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let base = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 23, minute: 0))!

        // Earlier today -> rolls over to tomorrow
        let next0200 = NightJobController.nextOccurrence(hour: 2, minute: 0, now: base, calendar: cal)
        let c1 = cal.dateComponents([.day, .hour, .minute], from: next0200)
        XCTAssertEqual(c1.day, 15)
        XCTAssertEqual(c1.hour, 2)
        XCTAssertEqual(c1.minute, 0)

        // Later today -> stays same day
        let next2330 = NightJobController.nextOccurrence(hour: 23, minute: 30, now: base, calendar: cal)
        let c2 = cal.dateComponents([.day, .hour, .minute], from: next2330)
        XCTAssertEqual(c2.day, 14)
        XCTAssertEqual(c2.hour, 23)
        XCTAssertEqual(c2.minute, 30)
    }

    func testBuildCleanUserPath() {
        let out = Shell.buildCleanUserPath("/usr/bin:/custom/bin:/usr/bin:/opt/homebrew/bin")
        let parts = out.split(separator: ":").map(String.init)
        XCTAssertEqual(parts.filter { $0 == "/usr/bin" }.count, 1)
        XCTAssertEqual(parts.filter { $0 == "/opt/homebrew/bin" }.count, 1)
        XCTAssertTrue(parts.contains("/usr/local/bin"))
        XCTAssertTrue(parts.contains("/custom/bin"))
    }

    func testBuildDaemonPlist() throws {
        let immediate = NightJobController.buildDaemonPlist(
            executablePath: "/usr/local/bin/ramsqueeze",
            specPath: "/tmp/spec.json",
            atHHMM: nil,
            launchdLogPath: "/tmp/launchd.log"
        )
        XCTAssertEqual(immediate["Label"] as? String, "com.ramsqueeze.night-job")
        XCTAssertEqual(immediate["RunAtLoad"] as? Bool, true)
        XCTAssertNil(immediate["StartCalendarInterval"])
        let data1 = try PropertyListSerialization.data(fromPropertyList: immediate, format: .xml, options: 0)
        XCTAssertFalse(data1.isEmpty)

        let scheduled = NightJobController.buildDaemonPlist(
            executablePath: "/usr/local/bin/ramsqueeze",
            specPath: "/tmp/spec.json",
            atHHMM: (hour: 2, minute: 15),
            launchdLogPath: "/tmp/launchd.log"
        )
        XCTAssertEqual(scheduled["RunAtLoad"] as? Bool, false)
        let calDict = scheduled["StartCalendarInterval"] as? [String: Int]
        XCTAssertEqual(calDict?["Hour"], 2)
        XCTAssertEqual(calDict?["Minute"], 15)
    }

    func testLiveSystemInspectionAPIs() {
        let snap = SystemInspect.getMemorySnapshot(includeMemoryPressurePercent: false)
        XCTAssertGreaterThan(snap.totalMB, 1024)
        XCTAssertGreaterThanOrEqual(snap.pageSize, 4096)

        let power = SystemInspect.getPowerStatus()
        if let pct = power.batteryPercent {
            XCTAssertTrue((0...100).contains(pct))
        }

        let procs = SystemInspect.listAllProcesses(includeRootRSSFallback: false)
        XCTAssertGreaterThan(procs.count, 50)
        XCTAssertTrue(procs.contains(where: { $0.pid == 1 }))
        XCTAssertTrue(procs.contains(where: { $0.pid == getppid() }))
        let ancestors = SystemInspect.getAncestorPIDs(from: procs)
        XCTAssertTrue(ancestors.contains(getpid()))
        XCTAssertTrue(ancestors.contains(getppid()))
    }

    func testTargetsHygiene() {
        let allStrings = Targets.bgProcessTargets
            + Targets.squeezeBgProcessTargets
            + Targets.squeezeRootProcessTargets
            + Targets.squeezeSystemDaemonProcs
            + Targets.extraHardAppleAgents
            + Targets.squeezeExtraAppleAgents
            + Array(Targets.terminalApps)
            + Targets.optionalSystemDaemons
        let forbidden = ["wimm", "micha", "memario"]
        for entry in allStrings {
            let low = entry.lowercased()
            for term in forbidden {
                XCTAssertFalse(low.contains(term), "Unexpected personal term '\(term)' in target '\(entry)'")
            }
        }
    }

    func testRunInteractivePreservesProcessGroup() {
        let rcPg = Shell.runInteractive("/bin/sh", [
            "-c",
            "test \"$(ps -o pgid= -p $$ | tr -d ' ')\" = \"\(getpgrp())\"",
        ])
        XCTAssertEqual(rcPg, 0)

        let rcCwd = Shell.runInteractive("/bin/sh", [
            "-c",
            "test \"$(pwd -P)\" = \"$(cd /tmp && pwd -P)\"",
        ], cwd: "/tmp")
        XCTAssertEqual(rcCwd, 0)
    }
}
