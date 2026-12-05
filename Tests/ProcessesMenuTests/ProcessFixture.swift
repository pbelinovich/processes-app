import Foundation
import Testing

/// A small non-platform executable that process and runner checks spawn as a harmless child.
/// The former standalone check executables re-ran themselves for this; under `swift test` the
/// running binary is the test helper, so the same fixture modes are compiled once per test run.
/// Platform binaries such as /bin/sleep can hide their environment from KERN_PROCARGS2, so a
/// locally built binary is needed wherever a check reads a child's markers.
enum ProcessFixture {
    private static let source = #"""
    #include <errno.h>
    #include <signal.h>
    #include <spawn.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/wait.h>
    #include <unistd.h>

    static int write_file(const char *path, const char *text) {
        FILE *file = fopen(path, "w");
        if (!file) return -1;
        fputs(text, file);
        return fclose(file);
    }

    int main(int argc, char **argv) {
        const char *hold = getenv("PROCESSES_EMPTY_ARGV_FIXTURE");
        if (hold && strcmp(hold, "hold") == 0) { sleep(60); return 0; }
        if (argc < 2) return 2;
        if (strcmp(argv[1], "--marker-child") == 0) { sleep(60); return 0; }
        if (strcmp(argv[1], "--hold-for-adoption") == 0) { sleep(8); return 0; }
        if (strcmp(argv[1], "--hold-detached") == 0) { sleep(2); return 0; }
        if (strcmp(argv[1], "--port-probe-child") == 0 && argc == 4) {
            signal(SIGTERM, SIG_IGN);
            char pid[32];
            snprintf(pid, sizeof pid, "%d", getpid());
            if (write_file(argv[2], pid) != 0) return 1;
            printf("p%d\nn*:8080\n", getpid());
            fflush(stdout);
            if (strcmp(argv[3], "closed") == 0) close(STDOUT_FILENO);
            sleep(30);
            return 0;
        }
        int detached = strcmp(argv[1], "--spawn-detached-after-leader") == 0;
        if ((detached || strcmp(argv[1], "--spawn-unmarked-after-leader") == 0) && argc == 5) {
            pid_t leader = (pid_t)atoi(argv[2]);
            if (write_file(argv[4], "") != 0) return 1;
            int waited = 0;
            while (getppid() == leader) {
                if (++waited > 200) return 1;
                usleep(10000);
            }
            posix_spawnattr_t attributes;
            if (posix_spawnattr_init(&attributes) != 0) return 1;
            if (detached && posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID) != 0) return 1;
            char *child_argv[] = { argv[0], detached ? "--hold-detached" : "--hold-for-adoption", NULL };
            char *empty_environment[] = { NULL };
            pid_t child = 0;
            int result = posix_spawn(&child, argv[0], NULL, &attributes, child_argv, empty_environment);
            posix_spawnattr_destroy(&attributes);
            if (result != 0) return 1;
            char text[32], partial[4096];
            snprintf(text, sizeof text, "%d", child);
            snprintf(partial, sizeof partial, "%s.partial", argv[3]);
            if (write_file(partial, text) != 0 || rename(partial, argv[3]) != 0) return 1;
            while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
            return 0;
        }
        return 2;
    }
    """#

    private static let compiled: Result<String, CompileFailure> = compile()

    struct CompileFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// Absolute path of the fixture executable, compiled on first use.
    static func path() throws -> String { try compiled.get() }

    private static func compile() -> Result<String, CompileFailure> {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("processes-fixture-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let sourceURL = directory.appendingPathComponent("fixture.c")
            try source.write(to: sourceURL, atomically: true, encoding: .utf8)
            let output = directory.appendingPathComponent("processes-fixture")
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compiler.arguments = ["clang", "-O1", "-o", output.path, sourceURL.path]
            let errors = Pipe()
            compiler.standardError = errors
            try compiler.run()
            let message = errors.fileHandleForReading.readDataToEndOfFile()
            compiler.waitUntilExit()
            guard compiler.terminationStatus == 0 else {
                return .failure(CompileFailure(description: "clang failed: " + String(decoding: message, as: UTF8.self)))
            }
            return .success(output.path)
        } catch {
            return .failure(CompileFailure(description: "could not build the process fixture: \(error)"))
        }
    }
}
