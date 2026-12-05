import Foundation
import Observation

@MainActor @Observable
final class MacProfileStore {
    private(set) var profiles: [MacProfile]
    private(set) var loadError: String?
    private let file: URL?

    init(file: URL? = nil, fixture: [MacProfile]? = nil) {
        if let fixture {
            self.file = nil
            profiles = fixture
            return
        }
        let file = file ?? URL.applicationSupportDirectory
            .appending(path: "PocketScreen/Macs.json")
        self.file = file
        profiles = []
        do {
            profiles = try JSONDecoder().decode([MacProfile].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            // This is a new installation.
        } catch {
            loadError = String(localized: "Couldn’t load your saved Macs.")
        }
    }

    func save(_ profile: MacProfile) throws {
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == profile.id }) {
            updated[index] = profile
        } else {
            updated.append(profile)
        }
        try replace(with: updated)
    }

    func remove(_ id: UUID) throws {
        try replace(with: profiles.filter { $0.id != id })
    }

    private func replace(with profiles: [MacProfile]) throws {
        if let file {
            guard loadError == nil else { throw CocoaError(.fileReadCorruptFile) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(profiles).write(to: file, options: [.atomic, .completeFileProtection])
        }
        self.profiles = profiles
    }
}
