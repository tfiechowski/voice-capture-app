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

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name", text: $destination.name); Toggle("Enabled", isOn: $destination.isEnabled) }
                if destination.config.kind == .webhook { webhookSections } else { folderSections }
                Section("Content") {
                    Toggle("Text notes", isOn: $destination.config.acceptsText)
                    Toggle("Voice notes", isOn: $destination.config.acceptsVoice)
                    Toggle("Deliver automatically", isOn: $destination.config.autoDeliver)
                    Picker("Text format", selection: $destination.config.textFormat) {
                        Text("Plain text").tag(TextFormat.plain); Text("Markdown").tag(TextFormat.markdown); Text("JSON").tag(TextFormat.json)
                    }
                    if destination.config.textFormat == .markdown { Toggle("YAML front matter", isOn: $destination.config.markdownFrontmatter) }
                    if destination.config.kind == .webhook {
                        Picker("Voice format", selection: $destination.config.voiceFormat) {
                            Text("Multipart form-data").tag(VoiceFormat.multipart)
                            Text("Raw M4A body").tag(VoiceFormat.rawM4A)
                            Text("JSON with Base64 audio").tag(VoiceFormat.jsonBase64)
                        }
                        if destination.config.voiceFormat == .multipart {
                            TextField("Audio field name", text: $destination.config.multipartFileField).textInputAutocapitalization(.never).autocorrectionDisabled()
                            TextField("Metadata field name", text: $destination.config.multipartMetadataField).textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                    } else { Text("Voice notes are saved as an .m4a file plus a .json metadata file.").font(.footnote).foregroundStyle(.secondary) }
                }
                if let saveError { Section { Text(saveError).foregroundStyle(.orange) } }
            }
            .navigationTitle(destination.name.isEmpty ? "New Destination" : destination.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { Task { await save() } }.bold() }
            }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                guard case let .success(url) = result, let bookmark = try? SecurityScopedFolderAccess.makeBookmark(for: url) else { saveError = "That folder can't be used."; return }
                destination.config.folderBookmark = bookmark; destination.config.folderName = url.lastPathComponent
                if destination.name.isEmpty { destination.name = url.lastPathComponent }
            }
        }
        .task { await load() }
    }

    @ViewBuilder private var webhookSections: some View {
        Section {
            TextField("https://example.com/hook", text: $destination.config.urlString)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Picker("Method", selection: $destination.config.method) { Text("POST").tag(HTTPMethod.post); Text("PUT").tag(HTTPMethod.put) }
            if let issue = DestinationValidator.urlIssue(destination.config.urlString), !destination.config.urlString.isEmpty {
                Text(issue).font(.footnote).foregroundStyle(.orange)
            }
        } header: { Text("Endpoint") } footer: { Text("HTTPS is required. Plain HTTP is allowed only for local development hosts (localhost, .local, IP addresses).") }

        Section("Authentication") {
            Picker("Method", selection: $destination.config.auth) {
                Text("None").tag(AuthMethod.none); Text("Bearer token").tag(AuthMethod.bearer); Text("Basic").tag(AuthMethod.basic)
            }
            if destination.config.auth == .bearer {
                SecureField("Token", text: Binding(get: { secrets.bearerToken ?? "" }, set: { secrets.bearerToken = $0 }))
            }
            if destination.config.auth == .basic {
                TextField("Username", text: $destination.config.basicUsername).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: Binding(get: { secrets.basicPassword ?? "" }, set: { secrets.basicPassword = $0 }))
            }
        }

        Section {
            ForEach($destination.config.headers) { $h in
                VStack(alignment: .leading) {
                    TextField("Header name", text: $h.name).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if h.isSecret {
                        SecureField("Value", text: Binding(get: { secrets.headerValues[h.id] ?? "" }, set: { secrets.headerValues[h.id] = $0 }))
                    } else { TextField("Value", text: $h.value).textInputAutocapitalization(.never).autocorrectionDisabled() }
                    Toggle("Store value in Keychain", isOn: $h.isSecret).font(.footnote)
                }
            }
            .onDelete { destination.config.headers.remove(atOffsets: $0) }
            Button("Add Header") { destination.config.headers.append(HeaderEntry()) }
        } header: { Text("Custom Headers") }

        Section {
            Button { Task { await test() } } label: { HStack { Text("Test Connection"); if testing { Spacer(); ProgressView() } } }.disabled(testing)
            if let r = testResult {
                Label(r.summary, systemImage: r.succeeded ? "checkmark.circle" : "xmark.circle").foregroundStyle(r.succeeded ? Color.primary : Color.orange).font(.footnote)
            }
        } footer: { Text("Sends one small JSON test message marked with the header X-Capture-Test: true.") }
    }

    @ViewBuilder private var folderSections: some View {
        Section {
            Button { pickingFolder = true } label: { LabeledContent("Folder", value: destination.config.folderName.isEmpty ? "Choose…" : destination.config.folderName) }
        } footer: { Text("Works with Files, iCloud Drive and other providers. Some providers do not allow unattended writes; if access is lost, captures stay on this iPhone and the delivery shows as failed so you can re-select the folder.") }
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
