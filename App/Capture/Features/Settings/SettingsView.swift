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
    @State private var confirmDeleteAll = false
    @State private var editing: DestinationEditorView.Target?

    var body: some View {
        NavigationStack {
            Form {
                destinationsSection
                Section("Recording") {
                    Picker("Audio Quality", selection: $quality) {
                        ForEach(RecordingQuality.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Toggle("Haptic Feedback", isOn: $haptics)
                }
                deliverySection
                storageSection
                shortcutsSection
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(item: $editing) { DestinationEditorView(target: $0) }
        }
    }

    private var destinationsSection: some View {
        Section {
            ForEach(library.destinations) { d in
                HStack {
                    Button { editing = .edit(d) } label: {
                        VStack(alignment: .leading) {
                            Text(d.name.isEmpty ? "Untitled" : d.name).foregroundStyle(.primary)
                            Text(d.config.kind == .webhook ? (URL(string: d.config.urlString)?.host ?? "Webhook") : "Folder: \(d.config.folderName)")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Toggle("Enabled", isOn: Binding(get: { d.isEnabled }, set: { v in Task { await deps.captureService.setDestinationEnabled(d.id, v); await library.reload() } }))
                        .labelsHidden()
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { Task { await deps.captureService.removeDestination(d.id); await library.reload() } }
                }
            }
            Menu { Button("Webhook", systemImage: "network") { editing = .newWebhook }
                   Button("Folder", systemImage: "folder") { editing = .newFolder } } label: { Label("Add Destination", systemImage: "plus") }
        } header: { Text("Destinations") } footer: {
            Text("Disabling a destination pauses its waiting deliveries. Removing one cancels them; the captures stay on this iPhone. Editing a destination does not redirect deliveries that are already queued; retry a failed delivery to use the new settings.")
        }
    }

    private var deliverySection: some View {
        Section {
            Toggle("Automatic Delivery", isOn: Binding(get: { automatic }, set: { v in
                automatic = v; Task { await deps.deliveryCoordinator.setAutomaticProcessing(v) } }))
            LabeledContent("Waiting", value: "\(library.counts.pending)")
            LabeledContent("Failed", value: "\(library.counts.failed)")
            Button("Sync Now") { Task { _ = await deps.captureService.syncPending() } }
            if library.counts.failed > 0 { Button("Retry All Failed") { Task { _ = await deps.deliveryCoordinator.retryAllFailed() } } }
            NavigationLink("Delivery Diagnostics") { DiagnosticsView() }
        } header: { Text("Delivery") } footer: {
            Text("Delivery is at-least-once: a network failure can cause a retry of something the server already accepted. Each request carries a stable Idempotency-Key so your endpoint can ignore repeats.")
        }
    }

    private var storageSection: some View {
        Section {
            Toggle("Auto-Delete Delivered Captures", isOn: Binding(get: { autoCleanup }, set: { v in
                autoCleanup = v
                if v { Task { await deps.runAutoCleanupIfEnabled() } }
            }))
            LabeledContent("Captures", value: "\(library.rows.count)")
            LabeledContent("Audio", value: library.audioBytes.formatted(.byteCount(style: .file)))
            let urls = library.rows.compactMap { $0.capture.audioRelativePath }.filter { deps.files.fileExists($0) }.map { deps.files.url(forRelativePath: $0) }
            if !urls.isEmpty { ShareLink(items: urls) { Label("Export All Audio…", systemImage: "square.and.arrow.up") } }
            Button("Delete All Local Captures…", role: .destructive) { confirmDeleteAll = true }
                .confirmationDialog("Delete every capture from this iPhone?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
                    Button("Delete All", role: .destructive) {
                        Task { for row in library.rows { await deps.captureService.deleteCapture(row.id) } }
                    }
                } message: { Text("Anything not yet delivered (\(library.counts.pending + library.counts.failed) waiting or failed) will be lost.") }
        } header: { Text("Storage") } footer: {
            Text("When on, captures older than \(SettingsKeys.autoCleanupDays) days are deleted from this iPhone once they have been delivered successfully to at least one destination. Captures that were never delivered are kept. Turning this on deletes any that already qualify.")
        }
    }

    private var shortcutsSection: some View {
        Section {
            Text("Capture adds four actions to the Shortcuts app: Record Voice Note, Write Thought, Save Text Note and Sync Pending Notes.")
            Text("To record with the Action Button: Settings → Action Button → Shortcut → Choose a Shortcut → Capture → Record Voice Note.")
            ShortcutsLink()
        } header: { Text("Shortcuts") } footer: {
            Text("You can also say “Record a voice note in Capture” to Siri, or use Back Tap (Settings → Accessibility → Touch → Back Tap).")
        }
    }
}

struct DiagnosticsView: View {
    @Environment(\.dependencies) private var deps
    @State private var items: [DeliverySnapshot] = []

    var body: some View {
        List {
            if items.isEmpty { Text("No waiting or failed deliveries.").foregroundStyle(.secondary) }
            ForEach(items) { d in
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.destinationName)
                    Text("\(d.status.rawValue) · attempts \(d.attemptCount)" + (d.lastHTTPStatus.map { " · HTTP \($0)" } ?? "")).font(.footnote)
                    if let e = d.lastError { Text(e).font(.footnote).foregroundStyle(.secondary) }
                    if let t = d.lastAttemptAt { Text("Last attempt \(t, format: .relative(presentation: .named))").font(.footnote).foregroundStyle(.secondary) }
                    Text("ID \(d.id.uuidString.prefix(8))").font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .navigationTitle("Diagnostics")
        .task { items = ((try? await deps.store.allDeliveries(in: [.pending, .preparing, .uploading, .retryScheduled, .failed])) ?? []).reversed() }
    }
}
