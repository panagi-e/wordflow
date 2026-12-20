// Section 12: first-run provisioning is idempotent and only a complete run
// writes the marker, so a partial install is always run over (AC-12.1-b). The
// marker is tied to the app version and the bundled backend, so an update
// re-provisions (AC-12.1-c).

import Foundation
import Testing
@testable import WordFlowCore

private final class FakeInstaller: RuntimeInstalling {
    var failOn: String?
    private(set) var steps: [String] = []

    func fetchPython(into runtime: URL) throws { try record("python") }
    func createEnvironment(at runtime: URL) throws {
        try record("env")
        // Like `uv venv`, leave an interpreter behind.
        let python = RuntimeLocation.venvPython(runtime: runtime)
        try FileManager.default.createDirectory(
            at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: python.path, contents: Data("#!/bin/sh\n".utf8),
            attributes: [.posixPermissions: 0o755])
    }
    func installDependencies(at runtime: URL) throws { try record("deps") }
    func verifyBackendStarts(at runtime: URL) throws { try record("verify") }

    private func record(_ step: String) throws {
        steps.append(step)
        if failOn == step { throw NSError(domain: "test", code: 1) }
    }
}

struct AC_12_ProvisioningTests {
    private func tempRuntime() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wordflow-provision-\(UUID().uuidString)")
        return url.appendingPathComponent("runtime")
    }

    @Test("AC-12.1-b a complete run writes the marker and is not a first run after")
    func test_complete_run_writes_marker() {
        let runtime = tempRuntime()
        defer { try? FileManager.default.removeItem(at: runtime.deletingLastPathComponent()) }
        let installer = FakeInstaller()
        let provisioner = Provisioner(runtime: runtime, installer: installer)

        #expect(Provisioner.isFirstRun(runtime: runtime))
        #expect(provisioner.provision() == .ready)
        #expect(installer.steps == ["python", "env", "deps", "verify"])
        #expect(!Provisioner.isFirstRun(runtime: runtime))
    }

    @Test("a failed step leaves it retryable and still a first run")
    func test_failed_step_is_retryable() {
        let runtime = tempRuntime()
        defer { try? FileManager.default.removeItem(at: runtime.deletingLastPathComponent()) }
        let installer = FakeInstaller()
        installer.failOn = "deps"
        let provisioner = Provisioner(runtime: runtime, installer: installer)

        if case .failed = provisioner.provision() {} else { Issue.record("expected a failed state") }
        #expect(Provisioner.isFirstRun(runtime: runtime), "no marker after a partial run")
    }

    @Test("AC-12.1-b an interrupted install (venv there, no marker) needs provisioning and resumes")
    func test_partial_install_is_detected_and_resumed() {
        let runtime = tempRuntime()
        defer { try? FileManager.default.removeItem(at: runtime.deletingLastPathComponent()) }
        // Simulate a run killed after the environment was created: the
        // interpreter exists (which used to be taken as "set up"), no marker.
        let first = FakeInstaller()
        first.failOn = "deps"
        _ = Provisioner(runtime: runtime, installer: first).provision()
        #expect(FileManager.default.isExecutableFile(
            atPath: RuntimeLocation.venvPython(runtime: runtime).path))
        #expect(Provisioner.needsProvisioning(runtime: runtime, marker: "m1"))

        // The next launch runs setup again over the partial runtime.
        let second = FakeInstaller()
        #expect(Provisioner(runtime: runtime, installer: second, marker: "m1").provision() == .ready)
        #expect(second.steps == ["python", "env", "deps", "verify"])
        #expect(!Provisioner.needsProvisioning(runtime: runtime, marker: "m1"))
    }

    @Test("a re-provision interrupted over a complete runtime is detected")
    func test_interrupted_reprovision_removes_old_marker() {
        let runtime = tempRuntime()
        defer { try? FileManager.default.removeItem(at: runtime.deletingLastPathComponent()) }
        #expect(Provisioner(runtime: runtime, installer: FakeInstaller(), marker: "m1").provision() == .ready)
        let failing = FakeInstaller()
        failing.failOn = "deps"
        _ = Provisioner(runtime: runtime, installer: failing, marker: "m1").provision()
        #expect(Provisioner.needsProvisioning(runtime: runtime, marker: "m1"))
    }

    @Test("a marker without its interpreter (environment deleted) needs provisioning")
    func test_missing_interpreter_needs_provisioning() throws {
        let runtime = tempRuntime()
        defer { try? FileManager.default.removeItem(at: runtime.deletingLastPathComponent()) }
        #expect(Provisioner(runtime: runtime, installer: FakeInstaller(), marker: "m1").provision() == .ready)
        try FileManager.default.removeItem(at: runtime.appendingPathComponent("venv"))
        #expect(Provisioner.needsProvisioning(runtime: runtime, marker: "m1"))
    }

    @Test("AC-12.1-c a marker from an older app version or backend needs provisioning")
    func test_marker_from_older_version_needs_provisioning() {
        let runtime = tempRuntime()
        defer { try? FileManager.default.removeItem(at: runtime.deletingLastPathComponent()) }
        let old = provisioningMarker(appVersion: "0.1.0", backendFingerprint: "aaaa")
        #expect(Provisioner(runtime: runtime, installer: FakeInstaller(), marker: old).provision() == .ready)
        #expect(!Provisioner.needsProvisioning(runtime: runtime, marker: old))

        let newApp = provisioningMarker(appVersion: "0.2.0", backendFingerprint: "aaaa")
        #expect(Provisioner.needsProvisioning(runtime: runtime, marker: newApp))
        let newBackend = provisioningMarker(appVersion: "0.1.0", backendFingerprint: "bbbb")
        #expect(Provisioner.needsProvisioning(runtime: runtime, marker: newBackend))
        // A runtime written by builds before the marker carried versions.
        #expect(Provisioner.needsProvisioning(runtime: runtime, marker: runtimeVersion))
    }

    @Test("AC-12.1-c the backend fingerprint changes when the bundled backend changes")
    func test_backend_fingerprint() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wordflow-backend-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let package = dir.appendingPathComponent("wordflow")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("[project]\n".utf8).write(to: dir.appendingPathComponent("pyproject.toml"))
        try Data("lock-1".utf8).write(to: dir.appendingPathComponent("uv.lock"))
        try Data("print(1)\n".utf8).write(to: package.appendingPathComponent("app.py"))

        let first = BackendFingerprint.of(directory: dir)
        #expect(first.count == 16)
        #expect(BackendFingerprint.of(directory: dir) == first, "stable for the same content")

        // Bytecode caches never change it.
        let cache = package.appendingPathComponent("__pycache__")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: cache.appendingPathComponent("app.cpython-311.pyc"))
        #expect(BackendFingerprint.of(directory: dir) == first)

        try Data("lock-2".utf8).write(to: dir.appendingPathComponent("uv.lock"))
        #expect(BackendFingerprint.of(directory: dir) != first)
    }

    @Test("the models marker lives in Application Support")
    func test_models_marker_location() {
        let support = URL(fileURLWithPath: "/tmp/wf-support")
        #expect(RuntimeLocation.modelsMarkerFile(under: support).path == "/tmp/wf-support/.models-ready")
    }
}
