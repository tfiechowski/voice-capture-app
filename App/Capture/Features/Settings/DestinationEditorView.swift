import SwiftUI
import UniformTypeIdentifiers
import CaptureKit

struct DestinationEditorView: View {
    enum Target: Identifiable {
        case newWebhook, newFolder, edit(Destination)
        var id: String { switch self { case .newWebhook: "new-webhook"; case .newFolder: "new-folder"; case let .edit(d): d.id.uuidString } }
    }

    let target: Target
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryModel.self) private var library
    @Environment(\.dependencies) private var deps

    @State private var destination = Destination(name: "", config: DestinationConfig())
    @State private var secrets = DestinationSecrets()
    @State private var loaded = false
    @State private var testResult: TestConnectionResult?
    @State private var testing = false
    @State private var pickingFolder = false
    @State private var saveError: String?
    @State private var confirmRemove = false

    var body: some View {
        VStack(spacing: 0) {
            HeaderBar(title: title) {
                Button("Cancel") { dismiss() }.buttonStyle(HeaderButtonStyle())
            } trailing: {
                Button("Save") { Task { await save() } }.buttonStyle(HeaderButtonStyle(kind: .prominent))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    LabeledField(label: "Name") {
                        TextField("", text: $destination.name, prompt: Text(destination.config.kind == .webhook ? "Home server" : "Obsidian inbox").foregroundStyle(Theme.muted))
                    }
                    if destination.config.kind == .webhook { webhookSections } else { folderSections }
                    contentSection
                    if let saveError {
                        Label(saveError, systemImage: "exclamationmark.triangle")
                            .font(Theme.text(.footnote)).foregroundStyle(Theme.accent).padding(.horizontal, 4)
                    }
                    if destination.config.kind == .webhook { testSection }
                    if case let .edit(d) = target {
                        Button("Remove destination") { confirmRemove = true }
                            .buttonStyle(OutlineButtonStyle(foreground: Theme.accent, height: 48))
                            .confirmationDialog("Remove \(d.name)?", isPresented: $confirmRemove, titleVisibility: .visible) {
                                Button("Remove", role: .destructive) {
                                    Task { await deps.captureService.removeDestination(d.id); await library.reload(); dismiss() }
                                }
                            } message: { Text("Its waiting deliveries are cancelled. The captures stay on this iPhone.") }
                    }
                }
                .padding(.horizontal, Theme.screenPadding).padding(.top, 8).padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Theme.bg.ignoresSafeArea())
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            guard case let .success(url) = result, let bookmark = try? SecurityScopedFolderAccess.makeBookmark(for: url) else { saveError = "That folder can't be used."; return }
            destination.config.folderBookmark = bookmark; destination.config.folderName = url.lastPathComponent
            if destination.name.isEmpty { destination.name = url.lastPathComponent }
        }
        .task { await load() }
    }

    private var title: String {
        switch target {
        case .newWebhook: "New webhook"
        case .newFolder: "New folder"
        case .edit: destination.name.isEmpty ? "Destination" : destination.name
        }
    }

    private func plainField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField("", text: text, prompt: Text(placeholder).foregroundStyle(Theme.muted))
            .textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    private func secretField(_ placeholder: String, text: Binding<String>) -> some View {
        SecureField("", text: text, prompt: Text(placeholder).foregroundStyle(Theme.muted))
    }

    private var contentSection: some View {
        CardSection(title: "Send", footer: destination.config.kind == .folder ? "Voice notes are saved as an .m4a file plus a .json metadata file." : nil) {
            ToggleRow(title: "Enabled", isOn: $destination.isEnabled)
            ToggleRow(title: "Text notes", isOn: $destination.config.acceptsText)
            ToggleRow(title: "Voice notes", isOn: $destination.config.acceptsVoice)
            ToggleRow(title: "Deliver automatically", isOn: $destination.config.autoDeliver)
            MenuRow(title: "Text format", selection: $destination.config.textFormat,
                    options: [("Plain text", .plain), ("Markdown", .markdown), ("JSON", .json)])
            if destination.config.textFormat == .markdown { ToggleRow(title: "YAML front matter", isOn: $destination.config.markdownFrontmatter) }
            if destination.config.kind == .webhook {
                MenuRow(title: "Voice format", selection: $destination.config.voiceFormat,
                        options: [("Multipart", .multipart), ("Raw M4A", .rawM4A), ("JSON + Base64", .jsonBase64)])
                if destination.config.voiceFormat == .multipart {
                    inlineField("Audio field", text: $destination.config.multipartFileField)
                    inlineField("Metadata field", text: $destination.config.multipartMetadataField)
                }
            }
        }
    }

    /// A card row with a right-aligned mono text field.
    private func inlineField(_ label: String, text: Binding<String>) -> some View {
        HStack(spacing: 12) {
            Text(label).font(Theme.text(.body)).foregroundStyle(Theme.ink)
            TextField(label, text: text).multilineTextAlignment(.trailing)
                .font(Theme.mono(.footnote)).foregroundStyle(Theme.muted).tint(Theme.accent)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        .frame(minHeight: 52)
    }

    @ViewBuilder private var webhookSections: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledField(label: "Endpoint") {
                plainField("https://example.com/hook", text: $destination.config.urlString).keyboardType(.URL)
            }
            if let issue = DestinationValidator.urlIssue(destination.config.urlString), !destination.config.urlString.isEmpty {
                Footnote(issue, color: Theme.accent)
            } else {
                Footnote("HTTPS is required. Plain HTTP is allowed only for local development hosts (localhost, .local, IP addresses).")
            }
        }

        CardSection(title: "Request") {
            MenuRow(title: "Method", selection: $destination.config.method, options: [("POST", .post), ("PUT", .put)])
            MenuRow(title: "Authentication", selection: $destination.config.auth, options: [("None", .none), ("Bearer token", .bearer), ("Basic", .basic)])
        }

        if destination.config.auth == .bearer {
            LabeledField(label: "Bearer token") {
                secretField("Token", text: Binding(get: { secrets.bearerToken ?? "" }, set: { secrets.bearerToken = $0 }))
            }
        }
        if destination.config.auth == .basic {
            LabeledField(label: "Username") { plainField("Username", text: $destination.config.basicUsername) }
            LabeledField(label: "Password") {
                secretField("Password", text: Binding(get: { secrets.basicPassword ?? "" }, set: { secrets.basicPassword = $0 }))
            }
        }

        CardSection(title: "Custom headers") {
            ForEach($destination.config.headers) { $h in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        plainField("Header name", text: $h.name).font(Theme.mono(.subheadline))
                        Button { destination.config.headers.removeAll { $0.id == h.id } } label: {
                            Image(systemName: "minus.circle").foregroundStyle(Theme.accent)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Remove header \(h.name)")
                    }
                    Group {
                        if h.isSecret {
                            secretField("Value", text: Binding(get: { secrets.headerValues[h.id] ?? "" }, set: { secrets.headerValues[h.id] = $0 }))
                        } else { plainField("Value", text: $h.value) }
                    }
                    .font(Theme.mono(.subheadline))
                    Toggle("Store value in Keychain", isOn: $h.isSecret).toggleStyle(CaptureToggleStyle())
                        .font(Theme.text(.footnote)).foregroundStyle(Theme.muted)
                }
                .tint(Theme.accent)
                .padding(.vertical, 12)
            }
            Button { destination.config.headers.append(HeaderEntry()) } label: {
                Label("Add header", systemImage: "plus")
                    .font(Theme.text(.body, .medium)).foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
        }
    }

    @ViewBuilder private var testSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { Task { await test() } } label: {
                HStack(spacing: 8) { Text("Test connection"); if testing { ProgressView().tint(Theme.ink) } }
            }
            .buttonStyle(OutlineButtonStyle(border: Theme.ink))
            .disabled(testing)
            if let r = testResult {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: r.succeeded ? "checkmark" : "xmark").foregroundStyle(Theme.accent).accessibilityHidden(true)
                    Text(r.summary)
                }
                .font(Theme.mono(.caption))
                .foregroundStyle(Color(hex: 0xEBE9E5))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(Color(hex: 0x171613), in: RoundedRectangle(cornerRadius: 12))
                .environment(\.colorScheme, .dark)
                .accessibilityElement(children: .combine)
                .accessibilityLabel((r.succeeded ? "Test succeeded: " : "Test failed: ") + r.summary)
            }
            Footnote("Sends one small JSON test message marked with the header X-Capture-Test: true.")
        }
    }

    @ViewBuilder private var folderSections: some View {
        CardSection(title: "Folder",
                    footer: "Works with Files, iCloud Drive and other providers. Some providers do not allow unattended writes; if access is lost, captures stay on this iPhone and the delivery shows as failed so you can re-select the folder.") {
            Button { pickingFolder = true } label: {
                CardRow(title: "Folder") { RowValue(destination.config.folderName.isEmpty ? "Choose…" : destination.config.folderName) }
            }
            .buttonStyle(PressableButtonStyle())
        }
    }

    private func load() async {
        guard !loaded else { return }
        loaded = true
        switch target {
        case .newWebhook: destination = Destination(name: "", config: DestinationConfig(kind: .webhook))
        case .newFolder: destination = Destination(name: "", config: DestinationConfig(kind: .folder, textFormat: .markdown))
        case let .edit(d): destination = d; secrets = (try? deps.credentials.secrets(for: d.id)) ?? DestinationSecrets()
        }
    }

    private func save() async {
        if destination.name.trimmingCharacters(in: .whitespaces).isEmpty { destination.name = destination.config.kind == .webhook ? (URL(string: destination.config.urlString)?.host ?? "Webhook") : destination.config.folderName }
        if let issue = DestinationValidator.issues(for: destination.config).first { saveError = issue; return }
        do { try await deps.captureService.saveDestination(destination, secrets: secrets); await library.reload(); dismiss() }
        catch { saveError = "Could not save. Credentials could not be stored in the Keychain." }
    }

    private func test() async {
        testing = true; defer { testing = false }
        testResult = await WebhookTester.run(destination: destination, secrets: secrets, files: deps.files)
    }
}
