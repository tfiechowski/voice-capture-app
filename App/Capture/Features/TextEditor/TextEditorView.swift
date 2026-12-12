import SwiftUI
import Observation
import CaptureKit

/// Owns draft persistence for the editor. Text is autosaved (debounced) to the database as a draft, so a crash,
/// a call, or a swipe to the app switcher never loses what was typed.
@MainActor
@Observable
final class EditorModel {
    var text = "" { didSet { if text != oldValue { scheduleAutosave() } } }
    private(set) var isSaving = false
    private(set) var errorMessage: String?
    private var draftID: UUID?
    private var autosave: Task<Void, Never>?
    private var loaded = false
    private let service: CaptureService

    init(service: CaptureService) { self.service = service }

    func load() async {
        guard !loaded else { return }
        loaded = true
        if let draft = await service.loadDraft() { draftID = draft.id; text = draft.text ?? "" }
    }

    private func scheduleAutosave() {
        guard loaded else { return }
        autosave?.cancel()
        autosave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))   // debounce, not a navigation delay
            guard !Task.isCancelled, let self else { return }
            await self.flush()
        }
    }

    func flush() async {
        autosave?.cancel()
        draftID = await service.autosaveDraft(text, id: draftID)
    }

    /// Returns true when saved and queued.
    func save() async -> Bool {
        isSaving = true; defer { isSaving = false }
        autosave?.cancel()
        do {
            try await service.saveText(text, draftID: draftID)
            draftID = nil; text = ""
            return true
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "Could not save."
            return false
        }
    }

    func discard() async {
        autosave?.cancel()
        if let draftID { await service.discardDraft(id: draftID) }
        draftID = nil; text = ""
    }
}

struct TextEditorView: View {
    @Environment(AppCoordinator.self) private var router
    @Environment(\.dependencies) private var deps
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: EditorModel?
    @State private var confirmClose = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HeaderBar(title: "New thought") {
                Button("Cancel") { close() }.buttonStyle(HeaderButtonStyle())
            } trailing: {
                Button("Save") { Task { if await model?.save() == true { Haptics.notify(.success); router.dismiss() } } }
                    .buttonStyle(HeaderButtonStyle(kind: .prominent))
                    .disabled(model?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            }
            if let model {
                @Bindable var model = model
                ZStack(alignment: .topLeading) {
                    if model.text.isEmpty {
                        Text("What's on your mind?").foregroundStyle(Theme.muted)
                            .padding(.top, 8).padding(.leading, 5).accessibilityHidden(true)
                    }
                    TextEditor(text: $model.text)
                        .focused($focused)
                        .foregroundStyle(Theme.ink).tint(Theme.accent)
                        .scrollContentBackground(.hidden)
                        .accessibilityLabel("Thought")
                }
                .font(Theme.text(.title3)).lineSpacing(6)
                .padding(.horizontal, 15).padding(.top, 4)
                HStack {
                    Text(model.text.isEmpty ? "" : "draft autosaved")
                    Spacer()
                    Text("\(model.text.count) chars")
                }
                .font(Theme.mono(.caption)).foregroundStyle(Theme.muted)
                .padding(.vertical, 12)
                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                .padding(.horizontal, 20)
                .accessibilityElement(children: .combine)
            } else {
                Spacer()
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .confirmationDialog("Discard this draft?", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Discard Draft", role: .destructive) { Task { await model?.discard(); router.dismiss() } }
            Button("Keep Draft for Later") { Task { await model?.flush(); router.dismiss() } }
            Button("Continue Editing", role: .cancel) {}
        }
        .alert("Couldn't save", isPresented: Binding(get: { model?.errorMessage != nil }, set: { _ in }), actions: { Button("OK") {} },
               message: { Text(model?.errorMessage ?? "") })
        .interactiveDismissDisabled(!(model?.text.isEmpty ?? true))
        .task {
            let m = EditorModel(service: deps.captureService)
            model = m
            await m.load()
            focused = true     // keyboard appears immediately
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { Task { await model?.flush() } } }
    }

    private func close() {
        if (model?.text.isEmpty ?? true) { Task { await model?.discard(); router.dismiss() } } else { confirmClose = true }
    }
}
