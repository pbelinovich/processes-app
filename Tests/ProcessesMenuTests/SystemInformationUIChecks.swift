import Foundation
import Darwin
import Testing
@testable import ProcessesMenu

@Suite
struct SystemInformationUIChecks {
    /// Uptime reflects elapsed wall time since the kernel boot timestamp.
    @Test func uptimeReflectsElapsedWallTime() async {
        let syntheticBoot = timeval(tv_sec: 1_000, tv_usec: 250_000)
        #expect(SystemInformation.elapsedUptime(bootTime: { syntheticBoot }, now: { 5_000.5 }) == 4_000.25)
        #expect(SystemInformation.elapsedUptime(bootTime: { syntheticBoot }, now: { 999 }) == 0)

        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        #expect(sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0)
        let bootTimestamp = Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000
        let before = Date().timeIntervalSince1970 - bootTimestamp
        let information = await SystemInformation.read()
        let after = Date().timeIntervalSince1970 - bootTimestamp
        #expect(information.uptime >= before - 0.1 && information.uptime <= after + 0.1)
    }
}
