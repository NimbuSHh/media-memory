import CryptoKit
import Foundation

/// Automatic reuse is limited to an observed local oMLX deployment. The file
/// revisions invalidate the proof on a local update without reading model weights.
struct DescriptionProof: Equatable, Sendable {
    private let revision: String

    static func local(_ configuration: ModelConfiguration) -> Self? {
        let model = configuration.description
        guard let endpoint = model.endpointURL, endpoint.isLoopbackHost,
              let port = endpoint.port, let worker = configuration.localWorker else { return nil }
        let root = URL(fileURLWithPath: NSString(string: worker.modelRootPath).expandingTildeInPath)
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".omlx")
        guard root.standardizedFileURL.path == home.appending(path: "models").path else { return nil }
        return try? Self(home: home, port: port, modelID: model.modelID)
    }

    init?(home: URL, port: Int, modelID: String) throws {
        let fm = FileManager.default
        let settings = home.appending(path: "settings.json")
        let models = home.appending(path: "models")
        let parts = modelID.components(separatedBy: "/")
        guard (parts.count == 1 || (parts.count == 2 && parts[0] == "mlx-community")),
              let name = parts.last, !name.isEmpty, name != ".", name != "..",
              let config = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any],
              let server = config["server"] as? [String: Any], server["port"] as? Int == port,
              let model = config["model"] as? [String: Any], model["model_dirs"] as? [String] == [models.path],
              model["model_fallback"] as? Bool == false else { return nil }

        let directories = [models, models.appending(path: "mlx-community")]
            .map { $0.appending(component: name) }.filter { fm.fileExists(atPath: $0.path) }
        guard directories.count == 1, let directory = directories.first,
              directory.resolvingSymlinksInPath().path == directory.path else { return nil }
        var files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        // Hugging Face download receipts are not inputs to the model.
        files.removeAll { $0.lastPathComponent == ".cache" }
        guard files.contains(where: { $0.lastPathComponent == "config.json" }),
              files.contains(where: { $0.pathExtension == "safetensors" }) else { return nil }
        files += [settings, home.appending(path: "model_settings.json")]
        // Refuse untracked nested directories, symlinks and missing files.
        var hash = SHA256()
        for url in files.sorted(by: { $0.path < $1.path }) {
            let stamp = try SourceVersion(url)
            hash.update(data: Data("\(url.path)\0\(stamp.device):\(stamp.inode):\(stamp.size):\(stamp.modified):\(stamp.changed)\n".utf8))
        }
        revision = Data(hash.finalize()).base64EncodedString()
    }

    func seal(request: String, value: SegmentDescription) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let json = try? encoder.encode(value) else { return nil }
        let prefix = Data("local-description-v1\n\(revision)\n\(request)\n".utf8)
        return Data(SHA256.hash(data: prefix + json)).base64EncodedString()
    }

    func accepts(_ candidate: VerifiedDescription.Candidate) -> Bool {
        guard let proof = candidate.proof else { return false }
        return proof == seal(request: candidate.digest, value: candidate.value)
    }
}
