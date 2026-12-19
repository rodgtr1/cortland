import Foundation

/// `cortland --version` (or `-v`): the version line, as Linux's Qt parser
/// prints it ("cortland 1.0.0"), answered before any window or GUI setup.
nonisolated enum VersionOption {
    /// The line to print for `arguments` (argv), or nil when they don't ask.
    static func answer(_ arguments: [String], bundle: Bundle = .main) -> String? {
        guard arguments.dropFirst().contains(where: { $0 == "--version" || $0 == "-v" }) else { return nil }
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return "cortland \(version.flatMap { $0.isEmpty ? nil : $0 } ?? "dev")"
    }
}
