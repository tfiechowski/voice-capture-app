import SwiftUI
import AppIntents
import CaptureKit

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryModel.self) private var library
    @Environment(\.dependencies) private var deps
    @AppStorage(SettingsKeys.automaticDelivery) private var automatic = true
    @AppStorage(SettingsKeys.recordingQuality) private var quality = RecordingQuality.standard.rawValue
    @AppStorage(SettingsKeys.haptics) private var haptics = true
    @AppStorage(SettingsKeys.autoCleanup) private var autoCleanup = false
    @AppStorage(SettingsKeys.appearance) private var appearance = AppearancePreference.system.rawValue
    @State private var confirmDeleteAll = false
    @State private var editing: DestinationEditorView.Target?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HeaderBar(title: "Settings") {
                    Color.clear.frame(width: 44, height: 44)
                } trailing: {
                    Button("Done") { dismiss() }.buttonStyle(HeaderButtonStyle(kind: .done))
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        destinationsSection
                        appearanceSection
                        deliverySection
                        recordingSection
                        storageSection
                        shortcutsSection
                    }
                    .padding(.horizontal, Theme.screenPadding).padding(.top, 4).padding(.bottom, 24)
                }
                .scrollIndicators(.hidden)
            }
            .background(Theme.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $editing) { DestinationEditorView(target: $0) }
        }
    }

    private var destinationsSection: some View {
        CardSection(title: "Destinations",
                    footer: "Disabling a destination pauses its waiting deliveries. Removing one cancels them; the captures stay on this iPhone. Editing a destination does not redirect deliveries that are already queued; retry a failed delivery to use the new settings.") {
            ForEach(library.destinations) { d in
                HStack(spacing: 12) {
                    Button { editing = .edit(d) } label: {
                        CardRow(title: d.name.isEmpty ? "Untitled" : d.name,
                                subtitle: d.config.kind == .webhook ? (URL(string: d.config.urlString)?.host ?? "webhook") : "folder: \(d.config.folderName)")
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityHint("Edit destination")
                    Toggle("Enable \(d.name)", isOn: Binding(get: { d.isEnabled }, set: { v in Task { await deps.captureService.setDestinationEnabled(d.id, v); await library.reload() } }))
                        .labelsHidden().toggleStyle(CaptureToggleStyle()).fixedSize()
                }
                .contextMenu {
                    Button("Edit", systemImage: "pencil") { editing = .edit(d) }
                    Button("Remove", systemImage: "trash", role: .destructive) { Task { await deps.captureService.removeDestination(d.id); await library.reload() } }
                }
            }
            Menu {
                Button("Webhook", systemImage: "network") { editing = .newWebhook }
                Button("Folder", systemImage: "folder") { editing = .newFolder }
            } label: {
                Label("Add destination", systemImage: "plus")
                    .font(Theme.text(.body, .medium)).foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
    }

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Appearance").padding(.horizontal, 4)
            HStack(spacing: 4) {
                ForEach(AppearancePreference.allCases) { option in
                    let selected = appearance == option.rawValue
                    Button { appearance = option.rawValue } label: {
                        Text(option.title)
                            .font(Theme.text(.subheadline, selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Theme.bg : Theme.ink)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(selected ? Theme.ink : .clear, in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(4)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
            .animation(.snappy(duration: 0.2), value: appearance)
            Footnote("System follows the iPhone's light or dark setting. Recording is always dark.")
        }
    }

    private var deliverySection: some View {
        CardSection(title: "Delivery",
                    footer: "Delivery is at-least-once: a network failure can cause a retry of something the server already accepted. Each request carries a stable Idempotency-Key so your endpoint can ignore repeats.") {
            ToggleRow(title: "Automatic delivery", isOn: Binding(get: { automatic }, set: { v in
                automatic = v; Task { await deps.deliveryCoordinator.setAutomaticProcessing(v) } }))
            CardRow(title: "Waiting · Failed") { RowValue("\(library.counts.pending) · \(library.counts.failed)") }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(library.counts.pending) waiting, \(library.counts.failed) failed")
            Button { Task { _ = await deps.captureService.syncPending() } } label: { CardRow(title: "Sync now") { chevron } }
                .buttonStyle(PressableButtonStyle())
            if library.counts.failed > 0 {
                Button { Task { _ = await deps.deliveryCoordinator.retryAllFailed() } } label: { CardRow(title: "Retry all failed", titleColor: Theme.accent) }
                    .buttonStyle(PressableButtonStyle())
            }
            NavigationLink { DiagnosticsView() } label: { CardRow(title: "Delivery diagnostics") { chevron } }
                .buttonStyle(PressableButtonStyle())
        }
    }

    private var recordingSection: some View {
        CardSection(title: "Recording") {
            MenuRow(title: "Audio quality", selection: $quality, options: RecordingQuality.allCases.map { ($0.title, $0.rawValue) })
            ToggleRow(title: "Haptic feedback", isOn: $haptics)
        }
    }

    private var storageSection: some View {
        CardSection(title: "Storage",
                    footer: "When on, captures older than \(SettingsKeys.autoCleanupDays) days are deleted from this iPhone once they have been delivered successfully to at least one destination. Captures that were never delivered are kept. Turning this on deletes any that already qualify.") {
            ToggleRow(title: "Auto-delete delivered", isOn: Binding(get: { autoCleanup }, set: { v in
                autoCleanup = v
                if v { Task { await deps.runAutoCleanupIfEnabled() } }
            }))
            CardRow(title: "Captures") { RowValue("\(library.rows.count)") }
            CardRow(title: "Audio") { RowValue(library.audioBytes.formatted(.byteCount(style: .file))) }
            let urls = library.rows.compactMap { $0.capture.audioRelativePath }.filter { deps.files.fileExists($0) }.map { deps.files.url(forRelativePath: $0) }
            if !urls.isEmpty {
                ShareLink(items: urls) { CardRow(title: "Export all audio") { Image(systemName: "square.and.arrow.up").foregroundStyle(Theme.muted) } }
                    .buttonStyle(PressableButtonStyle())
            }
            Button { confirmDeleteAll = true } label: { CardRow(title: "Delete all local captures…", titleColor: Theme.accent) }
                .buttonStyle(PressableButtonStyle())
                .confirmationDialog("Delete every capture from this iPhone?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
                    Button("Delete All", role: .destructive) {
                        Task { for row in library.rows { await deps.captureService.deleteCapture(row.id) } }
                    }
                } message: { Text("Anything not yet delivered (\(library.counts.pending + library.counts.failed) waiting or failed) will be lost.") }
        }
    }

    private var shortcutsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Shortcuts").padding(.horizontal, 4)
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Capture adds four actions to the Shortcuts app: Record Voice Note, Write Thought, Save Text Note and Sync Pending Notes.")
                    Text("To record with the Action Button: Settings → Action Button → Shortcut → Choose a Shortcut → Capture → Record Voice Note.")
                }
                .font(Theme.text(.subheadline)).foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 14)
                ShortcutsLink().padding(.vertical, 10).frame(maxWidth: .infinity)
            }
            Footnote("You can also say “Record a voice note in Capture” to Siri, or use Back Tap (Settings → Accessibility → Touch → Back Tap).")
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.muted)
    }
}

struct DiagnosticsView: View {
    @Environment(\.dependencies) private var deps
    @Environment(\.dismiss) private var dismiss
    @State private var items: [DeliverySnapshot] = []

    var body: some View {
        VStack(spacing: 0) {
            HeaderBar(title: "Diagnostics") {
                Button { dismiss() } label: { IconButtonLabel(systemImage: "chevron.left") }
                    .buttonStyle(PressableButtonStyle()).accessibilityLabel("Back")
            } trailing: { EmptyView() }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    SectionLabel("Waiting and failed").padding(.horizontal, 4)
                    if items.isEmpty {
                        Footnote("No waiting or failed deliveries.")
                    } else {
                        Card {
                            ForEach(items) { d in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(d.destinationName).font(Theme.text(.body)).foregroundStyle(Theme.ink)
                                        Spacer()
                                        Text(d.status.rawValue).font(Theme.mono(.caption))
                                            .foregroundStyle(d.status == .failed ? Theme.accent : Theme.muted)
                                    }
                                    Text("attempts \(d.attemptCount)" + (d.lastHTTPStatus.map { " · HTTP \($0)" } ?? ""))
                                        .font(Theme.mono(.caption)).foregroundStyle(Theme.muted)
                                    if let e = d.lastError { Text(e).font(Theme.text(.footnote)).foregroundStyle(Theme.muted) }
                                    if let t = d.lastAttemptAt {
                                        Text("Last attempt \(t, format: .relative(presentation: .named))").font(Theme.text(.footnote)).foregroundStyle(Theme.muted)
                                    }
                                    Text("ID \(d.id.uuidString.prefix(8))").font(Theme.mono(.caption2)).foregroundStyle(Theme.muted.opacity(0.7))
                                }
                                .padding(.vertical, 12)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.screenPadding).padding(.top, 4).padding(.bottom, 24)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task { items = ((try? await deps.store.allDeliveries(in: [.pending, .preparing, .uploading, .retryScheduled, .failed])) ?? []).reversed() }
    }
}
