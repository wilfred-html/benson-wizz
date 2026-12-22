import Combine
import Foundation

/// The things the user chose "Always allow" for, listed in Settings with a way to remove each one.
@MainActor
final class AlwaysAllowedStore: ObservableObject {
    struct Item: Codable, Equatable, Identifiable {
        let id: String
        let title: String
    }

    private static let key = "jarvis.alwaysAllowed"
    private let defaults: UserDefaults
    @Published private(set) var items: [Item]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
    }

    func contains(id: String) -> Bool { items.contains { $0.id == id } }

    func add(id: String, title: String) {
        guard !contains(id: id) else { return }
        items.append(Item(id: id, title: title))
        save()
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(items), forKey: Self.key)
    }
}
