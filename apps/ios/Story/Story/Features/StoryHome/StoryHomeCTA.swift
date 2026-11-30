import SwiftUI

/// Which actions the Story Home CTA row shows, picked from the Story's own state (pure, unit-tested).
///
/// The row is one cream primary pill plus an optional outlined secondary beside it. What is primary follows what the
/// person most likely wants next: capture while there is nothing to cut, cut once there is, watch once a current film
/// exists, update once the Moments moved on. No thresholds or flags: only readiness, the newest playable film and
/// whether that film still matches the Story.
enum StoryHomeCTA {
    enum Action: Equatable {
        case shoot                          // open the camera
        case addFromLibrary                 // import from Photos
        case create(enabled: Bool)          // first film; disabled until a Moment is plannable
        case viewFilm(outputId: UUID)       // play the current film
        case updateFilm(enabled: Bool)      // the Moments changed since the newest film: cut a fresh one
    }

    struct Plan: Equatable {
        let primary: Action
        let secondary: Action?
        /// The newest film when it is out of date, offered as a quiet "View previous film" link.
        let previousOutputId: UUID?
        /// Whether the standalone "+ Add from Library" link still shows (hidden when it is already the secondary).
        let showsAddLink: Bool
    }

    /// The newest film with a file on this device, and whether it still matches the Story.
    struct LatestFilm: Equatable {
        let outputId: UUID
        let isCurrent: Bool
    }

    static func plan(isActive: Bool, momentCount: Int, isPlannable: Bool, latest: LatestFilm?) -> Plan {
        if let latest {
            if latest.isCurrent {
                return Plan(primary: .viewFilm(outputId: latest.outputId), secondary: isActive ? .shoot : nil,
                            previousOutputId: nil, showsAddLink: isActive)
            }
            return Plan(primary: .updateFilm(enabled: isPlannable), secondary: isActive ? .shoot : nil,
                        previousOutputId: latest.outputId, showsAddLink: isActive)
        }
        if isActive && momentCount == 0 {
            return Plan(primary: .shoot, secondary: .addFromLibrary, previousOutputId: nil, showsAddLink: false)
        }
        if isPlannable {
            return Plan(primary: .create(enabled: true), secondary: isActive ? .shoot : nil,
                        previousOutputId: nil, showsAddLink: isActive)
        }
        if isActive {
            return Plan(primary: .shoot, secondary: .create(enabled: false), previousOutputId: nil, showsAddLink: true)
        }
        return Plan(primary: .create(enabled: false), secondary: nil, previousOutputId: nil, showsAddLink: false)
    }

    /// The newest film that has a file on disk. `isCurrent` is false when its source Moments changed (stale) or
    /// Moments were added to the Story after it was made. Moments the planner left out (no analysis yet, not on this
    /// device) do not count as new: that would mark every film out of date.
    static func latestFilm(outputs: [GeneratedOutputModel], momentAddedDates: [Date],
                           isStale: (GeneratedOutputModel) -> Bool,
                           fileExists: (String) -> Bool) -> LatestFilm? {
        let newest = outputs
            .filter { ($0.relativeFilePath.map { !$0.isEmpty && fileExists($0) }) ?? false }
            .max { $0.createdAt < $1.createdAt }
        guard let o = newest else { return nil }
        let added = newMomentCount(filmCreatedAt: o.createdAt, momentAddedDates: momentAddedDates)
        return LatestFilm(outputId: o.id, isCurrent: !isStale(o) && added == 0)
    }

    /// How many Moments were added after the film was made ("N new Moments since the last film").
    static func newMomentCount(filmCreatedAt: Date, momentAddedDates: [Date]) -> Int {
        momentAddedDates.filter { $0 > filmCreatedAt }.count
    }
}

/// One button in the Story Home CTA row: cream pill when prominent, outlined pill otherwise. Disabled keeps its outline
/// and dims (the reason is the visible status line under the row, not only an accessibility hint).
struct StoryHomeCTAButton: View {
    struct Spec: Equatable {
        let title: String          // English catalog key
        let systemImage: String
        let enabled: Bool
    }

    let spec: Spec
    let prominent: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: spec.systemImage).font(.system(size: 13, weight: .semibold))
                Text(LocalizedStringKey(spec.title)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(StoryTheme.body(15, prominent ? .semibold : .medium))
            // The secondary keeps its natural width so its label never collapses to an icon (device 2026-11-30:
            // "继续拍摄" was squeezed to a bare camera); the primary takes the rest of the row.
            .padding(.horizontal, prominent ? 0 : 20)
            .frame(maxWidth: prominent ? .infinity : nil).padding(.vertical, 16)
            .foregroundStyle(foreground)
            .background(prominent && spec.enabled ? StoryTheme.cream : Color.clear, in: Capsule())
            .overlay(Capsule().stroke(StoryTheme.cream.opacity(outlineOpacity), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!spec.enabled)
        .fixedSize(horizontal: !prominent, vertical: false)
    }

    private var foreground: Color {
        if !spec.enabled { return StoryTheme.textMuted }
        return prominent ? StoryTheme.ink : StoryTheme.cream.opacity(0.85)
    }

    private var outlineOpacity: Double {
        if prominent && spec.enabled { return 0 }
        return spec.enabled ? 0.25 : 0.12
    }
}
