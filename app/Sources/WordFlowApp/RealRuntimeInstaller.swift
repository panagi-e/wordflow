// The production installer behind first-run provisioning: the bundled uv binary
// fetches a standalone CPython build for Apple Silicon, creates the environment,
// and installs the backend that ships inside the app bundle with its MLX
// models extra, at the exact versions in the bundled uv.lock, so a fresh install
// today gets the same dependency set CI tested rather than whatever resolves
// (a fresh resolve once pulled a huggingface-hub that broke the model download).
// Ported from Polenta. Each step is idempotent.

import Foundation
import WordFlowCore

struct InstallerFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class RealRuntimeInstaller: RuntimeInstalling {
    private let bundledUV: URL
    let bundledBackend: URL

    init?(bundle: Bundle = .main) {
        guard let uv = bundle.url(forResource: "uv", withExtension: nil),
              let backend = bundle.url(forResource: "backend", withExtension: nil)
        else { return nil }
        self.bundledUV = uv
        self.bundledBackend = backend
    }

    private func pythonInstallDirectory(_ runtime: URL) -> URL {
        runtime.appendingPathComponent("python")
    }

    private func venv(_ runtime: URL) -> URL {
        runtime.appendingPathComponent("venv")
    }

    private func venvPython(_ runtime: URL) -> URL {
        RuntimeLocation.venvPython(runtime: runtime)
    }

    /// What a complete install of this bundle writes to the runtime marker: the
    /// app version plus a digest of the bundled backend, so an app update (or
    /// any backend change) re-provisions instead of keeping old backend code.
    func expectedMarker(bundle: Bundle = .main) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return provisioningMarker(
            appVersion: version, backendFingerprint: BackendFingerprint.of(directory: bundledBackend))
    }

    func fetchPython(into runtime: URL) throws {
        try runUV(["python", "install", "3.11",
                   "--install-dir", pythonInstallDirectory(runtime).path],
                  step: "fetching Python")
    }

    func createEnvironment(at runtime: URL) throws {
        try runUV(["venv", venv(runtime).path, "--python", "3.11", "--allow-existing"],
                  extraEnvironment: ["UV_PYTHON_INSTALL_DIR": pythonInstallDirectory(runtime).path],
                  step: "creating the environment")
    }

    func installDependencies(at runtime: URL) throws {
        // The models extra carries Parakeet and Whisper via MLX. Without it the
        // installed app could accept audio but never transcribe it. uv is run
        // from inside the backend directory, so a space in the bundle path (e.g.
        // a "Code projects" folder) never trips its requirement parser.
        let lock = bundledBackend.appendingPathComponent("uv.lock")
        if FileManager.default.fileExists(atPath: lock.path) {
            // Reproducible: install exactly the locked versions into the runtime
            // venv (--frozen never re-resolves or rewrites the lock), with the
            // backend itself as a normal, non-editable install so the runtime
            // never points into the app bundle.
            // --reinstall-package: uv would otherwise keep an installed
            // wordflow of the same version even when only its source changed
            // (an app update), and the runtime would run stale backend code.
            try runUV(["sync", "--frozen", "--no-dev", "--extra", "models", "--no-editable",
                       "--reinstall-package", "wordflow",
                       "--python", venvPython(runtime).path],
                      extraEnvironment: [
                          "UV_PROJECT_ENVIRONMENT": venv(runtime).path,
                          "UV_PYTHON_INSTALL_DIR": pythonInstallDirectory(runtime).path,
                      ],
                      workingDirectory: bundledBackend,
                      step: "installing the backend")
        } else {
            // A bundle built without the lock: fall back to resolving from
            // pyproject.toml (whose upper bounds keep known-breaking majors out).
            try runUV(["pip", "install", "--reinstall-package", "wordflow",
                       "--python", venvPython(runtime).path, ".[models]"],
                      workingDirectory: bundledBackend,
                      step: "installing the backend")
        }
    }

    func verifyBackendStarts(at runtime: URL) throws {
        // Import the backend and every model dependency, so a half-installed
        // environment fails here (and setup is offered again) rather than at the
        // first dictation.
        let process = Process()
        process.executableURL = venvPython(runtime)
        process.arguments = ["-c", "import wordflow, wordflow.download, fastapi, uvicorn, "
                             + "huggingface_hub, parakeet_mlx, mlx_whisper"]
        try run(process, step: "checking the backend")
    }

    // MARK: - Plumbing

    private func runUV(_ arguments: [String], extraEnvironment: [String: String] = [:],
                       workingDirectory: URL? = nil, step: String) throws {
        let process = Process()
        process.executableURL = bundledUV
        process.arguments = arguments
        if let workingDirectory { process.currentDirectoryURL = workingDirectory }
        var environment = ProcessInfo.processInfo.environment
        environment.merge(extraEnvironment) { _, new in new }
        process.environment = environment
        try run(process, step: step)
    }

    private func run(_ process: Process, step: String) throws {
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw InstallerFailure(message: "\(step) could not start: \(error.localizedDescription)")
        }
        // Drain stderr before waiting, so a chatty step can never fill the pipe
        // and hang setup.
        let errorData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: errorData, encoding: .utf8)?.suffix(300) ?? ""
            throw InstallerFailure(message: "\(step) failed. \(detail)")
        }
    }
}
