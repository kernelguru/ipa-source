import SwiftUI

// Bausteine für das Liquid-Glass-Design (iOS 26): ruhiger Farbverlauf als Hintergrund,
// darauf Glaskarten. Gleiche Handschrift wie Pangolin Admin.

struct AppBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        MeshGradient(width: 3, height: 3,
                     points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.55, 0.45], [1, 0.5], [0, 1], [0.5, 1], [1, 1]],
                     colors: scheme == .dark ? Self.dark : Self.light)
            .ignoresSafeArea()
    }

    private static func c(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(red: r, green: g, blue: b) }
    private static let dark = [
        c(0.05, 0.06, 0.15), c(0.11, 0.09, 0.29), c(0.04, 0.15, 0.21),
        c(0.13, 0.06, 0.24), c(0.06, 0.17, 0.30), c(0.03, 0.09, 0.18),
        c(0.02, 0.04, 0.11), c(0.10, 0.05, 0.20), c(0.03, 0.12, 0.14),
    ]
    private static let light = [
        c(0.84, 0.89, 1.00), c(0.90, 0.86, 1.00), c(0.80, 0.94, 0.97),
        c(0.93, 0.88, 0.99), c(0.80, 0.89, 0.99), c(0.86, 0.97, 0.94),
        c(0.95, 0.93, 1.00), c(0.84, 0.88, 0.99), c(0.88, 0.96, 0.98),
    ]
}

/// Bildschirm mit Hintergrund und untereinander liegenden Karten.
struct GlassScreen<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) { content }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
        }
        .background(AppBackground())
    }
}

struct GlassCard<Content: View>: View {
    var tint: Color?
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect(cornerRadius: 24))
            .glassEffect(tint.map { .regular.tint($0.opacity(0.28)) } ?? .regular, in: .rect(cornerRadius: 24))
    }
}

struct GlassHeader<Trailing: View>: View {
    let title: String
    var symbol: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 7) {
            if let symbol { Image(systemName: symbol) }
            Text(title).textCase(.uppercase)
            Spacer()
            trailing.textCase(nil)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.top, 12)
        .accessibilityAddTraits(.isHeader)
    }
}

extension GlassHeader where Trailing == EmptyView {
    init(_ title: String, _ symbol: String? = nil) {
        self.init(title: title, symbol: symbol) { EmptyView() }
    }
}

/// Zeile mit Symbol, Titel und Untertitel, z. B. in einer Karte als Link.
struct GlassRow: View {
    let symbol: String
    let title: String
    var subtitle: String?
    var color: Color = .accentColor
    var value: String?
    var chevron = true

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(color).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            if let value { Text(value).foregroundStyle(.secondary).monospacedDigit() }
            if chevron { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
        }
    }
}

/// Kachel mit großer Zahl.
struct StatTile: View {
    let title: String
    let symbol: String
    let value: String
    let caption: String
    let color: Color

    var body: some View {
        GlassCard(tint: color) {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: symbol).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                Text(value).font(.system(size: 32, weight: .bold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(.primary).lineLimit(1).minimumScaleFactor(0.6)
                Text(caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Leerer Zustand in einer Karte.
struct GlassEmpty<Action: View>: View {
    let title: String
    let symbol: String
    let text: String
    @ViewBuilder var action: Action

    var body: some View {
        GlassCard {
            VStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(.tint)
                Text(title).font(.headline)
                Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                action
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }
}

/// Auswählbare Zeile mit Häkchen.
struct ChoiceRow: View {
    let symbol: String
    let title: String
    var subtitle: String?
    let selected: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.title3).foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
        }
        .contentShape(.rect)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    /// Formulare und Listen auf dem Farbverlauf.
    func glassForm() -> some View {
        scrollContentBackground(.hidden).background(AppBackground())
    }

    /// Durchscheinender Zeilenhintergrund für Abschnitte in Formularen.
    func glassRows() -> some View {
        listRowBackground(Rectangle().fill(.ultraThinMaterial))
    }

    /// Breiter Hauptknopf.
    func primaryAction() -> some View {
        font(.headline).buttonStyle(.glassProminent).controlSize(.extraLarge).buttonSizing(.flexible)
    }
}
