import Foundation
import PackagePlugin

/// Runs `swift-format lint` on a target's Swift files during the build, so formatting
/// problems appear as build warnings in Xcode and in `swift build`. It runs again only
/// when one of the files or `.swift-format` changes.
///
/// Build plugins are sandboxed and can't change source files, so this only reports.
/// To fix what it reports, run `scripts/format.sh`.
@main
struct SwiftFormatLint: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        guard let target = target as? SourceModuleTarget else { return [] }
        let files = target.sourceFiles(withSuffix: "swift").map(\.url)
        guard !files.isEmpty else { return [] }
        let configuration = context.package.directoryURL.appending(path: ".swift-format")
        // A build command needs an output to know when it's up to date. An empty Swift
        // file is the one kind of output SwiftPM accepts without treating it as a resource.
        let stamp = context.pluginWorkDirectoryURL.appending(path: "SwiftFormatLint_\(target.name).swift")
        let script = """
            stamp="$1"; shift
            /usr/bin/xcrun swift-format lint "$@"
            status=$?
            printf '// swift-format lint ran on this target.\\n' > "$stamp"
            exit $status
            """
        return [
            .buildCommand(
                displayName: "swift-format lint \(target.name)",
                executable: URL(filePath: "/bin/sh"),
                arguments: ["-c", script, "sh", stamp.path, "--configuration", configuration.path, "--parallel"]
                    + files.map(\.path),
                inputFiles: files + [configuration],
                outputFiles: [stamp]
            )
        ]
    }
}
