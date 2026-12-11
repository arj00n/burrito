import Combine
import Foundation

/// `Burrito upload FILE… [--folder PATH] [--as-is] [--json]`, run from Terminal or by an
/// agent such as Claude Code: the same optimize-and-upload as ⌃⌥B, without any UI.
///
/// It runs in its own process, from the app's own binary, so it shares Burrito's keychain
/// key, settings and Recent Uploads, and works whether or not the menu-bar app is open.
enum BurritoCLI {
    private static let usage = """
    Usage: Burrito upload FILE… [--folder PATH] [--as-is] [--json]

      --folder PATH  ImageKit folder (default: the folder set in Burrito Settings)
      --as-is        Upload without optimizing
      --json         Print {"uploads":[{"file","link"}],"failures":[{"file","error"}]}

    Images, videos and PDFs are web-optimized first; lotties (.json, .lottie) always go
    up as they are. A taken name becomes name-2, name-3; nothing is ever replaced.
    Prints one link per line. Exits 1 if any file failed.
    """

    /// Returns an exit code if the arguments asked for the command line, nil to launch
    /// the app as usual.
    static func runIfRequested(_ arguments: [String] = CommandLine.arguments) -> Int32? {
        let args = Array(arguments.dropFirst())
        guard let command = args.first, !command.hasPrefix("-psn") else { return nil }
        guard command == "upload" else {
            if command == "help" || command == "--help" || command == "-h" {
                print(usage)
                return 0
            }
            return nil
        }

        var files: [URL] = []
        var folder = ImageKit.folder
        var asIs = false
        var json = false
        var rest = args.dropFirst().makeIterator()
        while let arg = rest.next() {
            switch arg {
            case "--folder":
                guard let value = rest.next(), !value.isEmpty else { return fail("--folder needs a path") }
                folder = value
            case "--as-is": asIs = true
            case "--json": json = true
            case "-h", "--help": print(usage); return 0
            default:
                guard !arg.hasPrefix("--") else { return fail("Unknown option \(arg)") }
                let url = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath).standardizedFileURL
                guard FileManager.default.fileExists(atPath: url.path) else { return fail("No such file: \(arg)") }
                files.append(url)
            }
        }
        guard !files.isEmpty else { return fail("No files given") }
        var storedKey = ImageKitKey.read()
        #if DEBUG
        storedKey = ProcessInfo.processInfo.environment["BURRITO_IMAGEKIT_KEY"] ?? storedKey
        #endif
        guard let key = storedKey else {
            return fail("No ImageKit key. Add one in Burrito → Settings → ImageKit.")
        }

        var exitCode: Int32 = 0
        Task { @MainActor in
            exitCode = await upload(files, to: folder, key: key, asIs: asIs, json: json)
            exit(exitCode)
        }
        dispatchMain()
    }

    private struct Outcome {
        var uploads: [(file: String, link: URL)] = []
        var failures: [(file: String, error: String)] = []
    }

    @MainActor
    private static func upload(_ files: [URL], to folder: String, key: String, asIs: Bool, json: Bool) async -> Int32 {
        var outcome = Outcome()
        var queue: [(source: URL, file: URL, name: String?)] = []

        let toOptimize = asIs ? [] : files.filter { !ImageKit.isPassthrough($0) }
        let untouched = files.filter { asIs || ImageKit.isPassthrough($0) }

        // Optimized copies go to a throwaway folder, so an agent working in a repo doesn't
        // leave "Optimized Files" folders behind.
        let workFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Burrito-upload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: workFolder) }

        if !toOptimize.isEmpty {
            try? FileManager.default.createDirectory(at: workFolder, withIntermediateDirectories: true)
            let processor = ImageProcessor()
            processor.processDroppedURLs(toOptimize, strategy: .webOptimized, into: workFolder)
            for await running in processor.$isBatchRunning.values where !running { break }
            for job in processor.jobs {
                if let output = job.outputURL {
                    queue.append((job.sourceURL, output, nil))
                } else if case let .failed(failure) = job.state {
                    outcome.failures.append((job.sourceURL.path, failure.message))
                } else {
                    outcome.failures.append((job.sourceURL.path, "Not optimized"))
                }
            }
        }
        queue += untouched.map { ($0, $0, ImageKit.passthroughName(for: $0)) }

        for item in queue {
            do {
                let link = try await ImageKit.upload(item.file, named: item.name, to: folder, privateKey: key)
                outcome.uploads.append((item.source.path, link))
                if !json { print(link.absoluteString) }
            } catch {
                outcome.failures.append((item.source.path, error.localizedDescription))
            }
        }
        RecentUploads.add(outcome.uploads.map(\.link))

        if json {
            let report: [String: Any] = [
                "uploads": outcome.uploads.map { ["file": $0.file, "link": $0.link.absoluteString] },
                "failures": outcome.failures.map { ["file": $0.file, "error": $0.error] },
            ]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .withoutEscapingSlashes]) {
                print(String(decoding: data, as: UTF8.self))
            }
        } else {
            for failure in outcome.failures {
                FileHandle.standardError.write(Data("Failed: \(failure.file): \(failure.error)\n".utf8))
            }
        }
        return outcome.failures.isEmpty ? 0 : 1
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("burrito: \(message)\n\n\(usage)\n".utf8))
        return 64
    }
}
