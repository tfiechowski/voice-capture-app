import SwiftUI
import CaptureKit

struct HomeView: View {
    @Environment(AppCoordinator.self) private var router
    @Environment(LibraryModel.self) private var library
    @Environment(\.dependencies) private var deps
    @State private var showSettings = false
    @State private var addingDestination: DestinationEditorView.Target?

    var body: some View {
        @Bindable var router = router
        NavigationStack {
            VStack(spacing: 0) {
                header
                if let error = deps.startupError { startupBanner(error) }
                if library.rows.isEmpty { FirstRunView(showsAddDestination: library.destinations.isEmpty) { addingDestination = $0 } }
                else { list }
                captureBar
            }
            .background(Theme.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: UUID.self) { CaptureDetailView(captureID: $0) }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(item: $addingDestination) { DestinationEditorView(target: $0) }
            .fullScreenCover(isPresented: Binding(get: { router.presented != nil }, set: { if !$0 { router.dismiss() } })) {
                switch router.presented {
                case .recording: RecordingView()
                case .editor: TextEditorView()
                case nil: EmptyView()
                }
            }
            .task { await library.observeChanges() }
        }
    }

    private var header: some View {
        HStack {
            HStack(spacing: 10) {
                Image("Logo").resizable().frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
                Text("Capture").font(Theme.text(.title2, .semibold)).tracking(-0.4).foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer()
            Button { showSettings = true } label: { IconButtonLabel(systemImage: "slider.horizontal.3") }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Settings")
        }
        .padding(.horizontal, Theme.screenPadding)
        .padding(.top, 8).padding(.bottom, 16)
    }

    private func startupBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.accent).accessibilityHidden(true)
            Text(message).font(Theme.text(.footnote)).foregroundStyle(Theme.ink)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
        .padding(.horizontal, Theme.screenPadding).padding(.bottom, 16)
    }

    // MARK: List

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                statusBanner
                ForEach(Array(sections.enumerated()), id: \.element.title) { index, section in
                    SectionLabel(section.title)
                        .padding(.top, index == 0 ? 0 : 18).padding(.bottom, 8)
                    ForEach(section.rows) { row in
                        NavigationLink(value: row.id) { CaptureRowView(row: row) }
                            .buttonStyle(PressableButtonStyle())
                    }
                }
            }
            .padding(.horizontal, Theme.screenPadding)
            .padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
    }

    /// "1 failed, 1 waiting · Both are saved on this iPhone." Shown only when something is not delivered.
    @ViewBuilder private var statusBanner: some View {
        let c = library.counts
        let total = c.failed + c.pending
        if total > 0 {
            let headline = [c.failed > 0 ? "\(c.failed) failed" : nil, c.pending > 0 ? "\(c.pending) waiting" : nil]
                .compactMap { $0 }.joined(separator: ", ")
            let reassurance = switch total {
            case 1: "It is saved on this iPhone."
            case 2: "Both are saved on this iPhone."
            default: "All are saved on this iPhone."
            }
            Button { showSettings = true } label: {
                HStack(spacing: 12) {
                    Circle().strokeBorder(Theme.accent, lineWidth: 2).frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(headline).font(Theme.text(.body, .medium)).foregroundStyle(Theme.ink)
                        Text(reassurance).font(Theme.text(.footnote)).foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens settings")
            .padding(.bottom, 20)
        }
    }

    private struct DaySection { let title: String; let rows: [LibraryModel.Row] }

    /// Rows grouped by calendar day, newest first ("Today", "Yesterday", then dates).
    private var sections: [DaySection] {
        let calendar = Calendar.current
        var result: [(day: Date, rows: [LibraryModel.Row])] = []
        for row in library.rows {      // already newest first
            let day = calendar.startOfDay(for: row.capture.createdAt)
            if result.last?.day == day { result[result.count - 1].rows.append(row) } else { result.append((day, [row])) }
        }
        return result.map { DaySection(title: Self.dayTitle($0.day, calendar: calendar), rows: $0.rows) }
    }

    private static func dayTitle(_ day: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let sameYear = calendar.isDate(day, equalTo: .now, toGranularity: .year)
        return day.formatted(sameYear ? .dateTime.weekday(.abbreviated).month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
    }

    // MARK: Bottom bar

    private var captureBar: some View {
        HStack(spacing: 10) {
            Button { router.submit(.startRecording) } label: {
                Label("Record voice note", systemImage: "mic")
                    .font(Theme.text(.body, .medium)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .background(Theme.rec, in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(PressableButtonStyle())
            Button { router.submit(.writeThought) } label: {
                Image(systemName: "pencil").font(.system(size: 20)).foregroundStyle(Theme.ink)
                    .frame(width: 64, height: 64)
                    .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line))
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("Write thought")
        }
        .padding(.horizontal, Theme.screenPadding).padding(.top, 14).padding(.bottom, 8)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

// MARK: - First run

private struct FirstRunView: View {
    let showsAddDestination: Bool
    let add: (DestinationEditorView.Target) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                (Text("Your thoughts, straight to your own backend. ")
                 + Text("Nobody in between.").foregroundStyle(Theme.muted))
                    .font(Theme.text(.largeTitle, .medium)).tracking(-1)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    step("01", Text("Record or write. It is saved on this iPhone first."))
                    step("02", Text("Add a webhook or a folder to receive your notes."))
                    step("03", Text("Set the Action Button to ") + Text("Record Voice Note").fontWeight(.semibold) + Text("."))
                }
                .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
                if showsAddDestination {
                    Menu {
                        Button("Webhook", systemImage: "network") { add(.newWebhook) }
                        Button("Folder", systemImage: "folder") { add(.newFolder) }
                    } label: {
                        Label("Add a destination", systemImage: "plus")
                            .font(Theme.text(.body, .medium)).foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
                            .contentShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, minHeight: 0)
            .padding(.vertical, 24)
        }
        .defaultScrollAnchor(.center)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func step(_ number: String, _ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(number).font(Theme.mono(.footnote)).foregroundStyle(Theme.accent).accessibilityHidden(true)
            text.font(Theme.text(.body)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 14)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

// MARK: - Row

struct CaptureRowView: View {
    let row: LibraryModel.Row

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: row.capture.kind == .voice ? "waveform" : "text.alignleft")
                .font(.system(size: 15)).foregroundStyle(Theme.ink)
                .frame(width: 36, height: 36)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.capture.kind == .voice ? "Voice note" : row.capture.displayTitle)
                    .font(Theme.text(.body)).foregroundStyle(Theme.ink).lineLimit(1)
                Text(meta).font(Theme.mono(.caption)).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 8)
            status
        }
        .frame(minHeight: 68)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        .accessibilityElement(children: .combine)
        .accessibilityHint(row.summary.label)
    }

    private var meta: String {
        let time = row.capture.createdAt.formatted(date: .omitted, time: .shortened)
        if row.capture.kind == .voice {
            let s = Int(row.capture.durationSeconds.rounded())
            return "\(time) · " + String(format: "%02d:%02d", s / 60, s % 60)
        }
        return "\(time) · text"
    }

    private var status: some View {
        let (symbol, word): (String, String) = switch row.summary {
        case .storedLocally: ("iphone", "on device")
        case .waiting: ("clock", "waiting")
        case .failed: ("exclamationmark.triangle", "failed")
        case .delivered: ("checkmark", "delivered")
        case .unusable: ("exclamationmark.triangle", "damaged")
        }
        return HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium))
            Text(word).font(Theme.mono(.caption2))
        }
        .foregroundStyle(row.summary.needsAttention ? Theme.accent : Theme.muted)
        .accessibilityHidden(true)
    }
}
