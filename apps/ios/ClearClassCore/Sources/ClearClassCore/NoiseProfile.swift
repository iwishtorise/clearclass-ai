import Foundation

/// Perfis de mascaramento. Os mesmos quatro perfis do desktop.
public enum NoiseProfile: String, CaseIterable, Identifiable, Sendable {
    case white
    case pink
    case brown
    case ambient

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .white: return "Branco"
        case .pink: return "Rosa"
        case .brown: return "Castanho"
        case .ambient: return "Ambiente"
        }
    }

    public var hint: String {
        switch self {
        case .white: return "Energia igual em todas as frequências"
        case .pink: return "Menos energia nos agudos"
        case .brown: return "Grave e profundo"
        case .ambient: return "Textura suave de sala"
        }
    }
}
