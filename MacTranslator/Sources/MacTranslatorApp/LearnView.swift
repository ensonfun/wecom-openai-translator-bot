import Combine
import MacTranslatorCore
import SwiftUI

private enum LearnTrack: String, CaseIterable, Identifiable {
    case weakness
    case scene

    var id: String { rawValue }
    var title: String {
        switch self {
        case .weakness: "Weakness Practice"
        case .scene: "Scene Fluency"
        }
    }

    var compactTitle: String {
        switch self {
        case .weakness: "Weakness"
        case .scene: "Scenes"
        }
    }
}

private final class LearningAnswerDraft: ObservableObject {
    @Published var answer = ""
}

private final class LearningAnswerDraftStore {
    private var draftsByQuestionID: [UUID: LearningAnswerDraft] = [:]

    func draft(for questionID: UUID) -> LearningAnswerDraft {
        if let draft = draftsByQuestionID[questionID] {
            return draft
        }
        let draft = LearningAnswerDraft()
        draftsByQuestionID[questionID] = draft
        return draft
    }

    func answers(for questionIDs: [UUID]) -> [UUID: String] {
        Dictionary(
            uniqueKeysWithValues: questionIDs.map {
                ($0, draft(for: $0).answer)
            }
        )
    }

    func isComplete(_ questionID: UUID) -> Bool {
        Self.isComplete(draft(for: questionID).answer)
    }

    static func isComplete(_ answer: String) -> Bool {
        !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct LearningBatchEditor: View {
    let batch: [LearningAttemptSnapshot]
    let isWorking: Bool
    let draftStore: LearningAnswerDraftStore
    let onReplace: () -> Void
    let onSubmit: ([UUID: String]) -> Void

    @State private var completedQuestionIDs: Set<UUID>
    @State private var draftError: String?

    init(
        batch: [LearningAttemptSnapshot],
        isWorking: Bool,
        draftStore: LearningAnswerDraftStore,
        onReplace: @escaping () -> Void,
        onSubmit: @escaping ([UUID: String]) -> Void
    ) {
        self.batch = batch
        self.isWorking = isWorking
        self.draftStore = draftStore
        self.onReplace = onReplace
        self.onSubmit = onSubmit
        _completedQuestionIDs = State(
            initialValue: Set(
                batch.compactMap {
                    draftStore.isComplete($0.question.id) ? $0.question.id : nil
                }
            )
        )
    }

    var body: some View {
        ForEach(Array(batch.enumerated()), id: \.element.id) { index, attempt in
            LearningExpressionEditorRow(
                attempt: attempt,
                index: index,
                draft: draftStore.draft(for: attempt.question.id),
                onCompletionChanged: { questionID, isComplete in
                    draftError = nil
                    if isComplete {
                        completedQuestionIDs.insert(questionID)
                    } else {
                        completedQuestionIDs.remove(questionID)
                    }
                }
            )
        }

        HStack {
            Button("Replace batch", action: onReplace)
                .disabled(isWorking)

            Spacer()

            Button {
                let answers = draftStore.answers(for: batch.map { $0.question.id })
                let missingIndex = batch.firstIndex {
                    !LearningAnswerDraftStore.isComplete(answers[$0.question.id] ?? "")
                }
                if let missingIndex {
                    completedQuestionIDs.remove(batch[missingIndex].question.id)
                    draftError = LearningStoreError.incompleteAnswers(missingIndex + 1)
                        .localizedDescription
                    return
                }
                draftError = nil
                onSubmit(answers)
            } label: {
                if isWorking {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Check all five", systemImage: "checkmark.circle.fill")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(
                batch.count != LearningEngine.expressionBatchSize
                    || completedQuestionIDs.count != batch.count
                    || isWorking
            )
        }

        if let draftError {
            Text(draftError)
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}

private struct LearningExpressionEditorRow: View {
    let attempt: LearningAttemptSnapshot
    let index: Int
    @ObservedObject private var draft: LearningAnswerDraft
    let onCompletionChanged: (UUID, Bool) -> Void

    init(
        attempt: LearningAttemptSnapshot,
        index: Int,
        draft: LearningAnswerDraft,
        onCompletionChanged: @escaping (UUID, Bool) -> Void
    ) {
        self.attempt = attempt
        self.index = index
        _draft = ObservedObject(wrappedValue: draft)
        self.onCompletionChanged = onCompletionChanged
    }

    private var answerBinding: Binding<String> {
        Binding(
            get: { draft.answer },
            set: { newValue in
                let wasComplete = LearningAnswerDraftStore.isComplete(draft.answer)
                draft.answer = newValue
                let isComplete = LearningAnswerDraftStore.isComplete(newValue)
                if wasComplete != isComplete {
                    onCompletionChanged(attempt.question.id, isComplete)
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LearningExpressionPrompt(attempt: attempt, index: index)

            ZStack(alignment: .topLeading) {
                if draft.answer.isEmpty {
                    Text("Write your English expression…")
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
                TextEditor(text: answerBinding)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(6)
            }
            .frame(minHeight: 90)
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.primary.opacity(0.12))
            }
        }
        .padding(16)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct LearningExpressionPrompt: View {
    let attempt: LearningAttemptSnapshot
    let index: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Expression \(index + 1)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                if !attempt.question.context.isEmpty {
                    Text(attempt.question.context)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(attempt.question.prompt)
                .font(.title3.weight(.medium))
                .lineSpacing(4)
                .textSelection(.enabled)
        }
    }
}

private enum SceneFluencySection: String, CaseIterable, Identifiable {
    case today
    case scenes
    case phrasebook
    case progress

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

struct LearnView: View {
    let isActive: Bool

    @StateObject private var viewModel = LearningViewModel()
    @State private var isShowingDebug = false
    @AppStorage("learnSelectedTrack") private var selectedTrackRaw = LearnTrack.scene.rawValue
    @State private var sceneSection = SceneFluencySection.today
    @State private var answerDraftStore = LearningAnswerDraftStore()

    private var selectedTrack: LearnTrack {
        get { LearnTrack(rawValue: selectedTrackRaw) ?? .scene }
        nonmutating set { selectedTrackRaw = newValue.rawValue }
    }

    init(isActive: Bool = true) {
        self.isActive = isActive
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)

            if let error = viewModel.errorMessage {
                errorBanner(error)
            }

            if viewModel.isLoading, viewModel.dashboard == nil {
                loadingState
            } else {
                trackContent
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if isActive {
                viewModel.start()
            }
        }
        .onChange(of: isActive) { _, active in
            if active {
                viewModel.start()
            }
        }
        .sheet(isPresented: $isShowingDebug) {
            LearningDebugView(
                entries: viewModel.debugEntries,
                onClear: viewModel.clearDebugEntries
            )
        }
    }

    private var trackPicker: some View {
        Picker(
            "Learning track",
            selection: Binding(
                get: { selectedTrack },
                set: { selectedTrack = $0 }
            )
        ) {
            ForEach(LearnTrack.allCases) { track in
                Text(track.compactTitle).tag(track)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 220)
        .accessibilityLabel("Learning track")
    }

    @ViewBuilder
    private var trackContent: some View {
        switch selectedTrack {
        case .weakness:
            ScrollView {
                if let session = viewModel.dashboard?.activeSession {
                    practiceView(session)
                } else {
                    readyView
                }
            }
        case .scene:
            sceneFluencyContent
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.orange, Color.pink],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "character.book.closed.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("English Learning")
                    .font(.headline)
                HStack(spacing: 6) {
                    if viewModel.isSyncing {
                        ProgressView().controlSize(.mini)
                    }
                    Text(viewModel.syncMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            trackPicker

            if viewModel.isWorking || viewModel.isSyncing {
                Button {
                    viewModel.cancelCurrentRequest()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .foregroundStyle(.red)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .help("Cancel the current Learn request")
            }

            Button {
                viewModel.reloadDebugEntries()
                isShowingDebug = true
            } label: {
                Image(systemName: "ladybug")
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .help("Show Learn debug information")

            Button {
                viewModel.startHistorySync()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isSyncing || viewModel.isWorking || !viewModel.hasAPIKey)
            .help("Analyze recent chats")

            Button {
                viewModel.exportProgress()
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .disabled((viewModel.dashboard?.analyzedTurnCount ?? 0) == 0)
            .help("Export learning event archive")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text("Preparing five expressions from your recent chats…")
                .font(.headline)
            Text("Only new chat history is analyzed.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var sceneFluencyContent: some View {
        if let session = viewModel.dashboard?.sceneFluency.activeSession {
            ScrollView {
                scenePracticeView(session)
            }
        } else {
            VStack(spacing: 0) {
                Picker("Scene Fluency section", selection: $sceneSection) {
                    ForEach(SceneFluencySection.allCases) { section in
                        Text(section.title).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 520)
                .padding(.horizontal, 20)
                .padding(.vertical, 6)

                ScrollView {
                    switch sceneSection {
                    case .today:
                        sceneTodayView
                    case .scenes:
                        sceneLibraryView
                    case .phrasebook:
                        phrasebookView
                    case .progress:
                        independentProgressView
                    }
                }
            }
        }
    }

    private var sceneTodayView: some View {
        let sceneDashboard = viewModel.dashboard?.sceneFluency ?? .empty
        return VStack(alignment: .leading, spacing: 18) {
            if let completed = sceneDashboard.latestCompletedSession,
               !completed.summary.isEmpty {
                Label(completed.summary, systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }

            VStack(alignment: .leading, spacing: 14) {
                Label("Scene Fluency", systemImage: "bubble.left.and.bubble.right.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.blue)
                Text("Practise the expressions you need at work")
                    .font(.title2.weight(.semibold))
                Text(
                    "Each five-expression batch focuses on one reusable sentence pattern. "
                        + "Due patterns come back before new material. A difficult pattern gets at most two batches a day, then returns on a later day."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)

                if sceneDashboard.patterns.isEmpty {
                    Text(
                        "No scene patterns have been extracted yet. Analyze your chat history to build your personal scene library."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    Button {
                        viewModel.startHistorySync()
                    } label: {
                        Label("Analyze recent chats", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isSyncing || !viewModel.hasAPIKey)
                } else {
                    HStack(spacing: 14) {
                        sceneMetric(
                            value: "\(Int((sceneDashboard.mastery * 100).rounded()))%",
                            label: "Overall fluency"
                        )
                        sceneMetric(
                            value: "\(sceneDashboard.duePatternCount)",
                            label: "Due patterns"
                        )
                        sceneMetric(
                            value: "\(sceneDashboard.patterns.count)",
                            label: "Active patterns"
                        )
                    }

                    if canStartScenePractice(sceneID: nil) {
                        Button {
                            viewModel.startOrResumeSceneSession()
                        } label: {
                            if viewModel.isWorking {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Start today's scene practice", systemImage: "play.fill")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(viewModel.isWorking || viewModel.isSyncing || !viewModel.hasAPIKey)
                    } else {
                        doneForTodayLabel
                    }
                }
            }
            .padding(22)
            .background(
                LinearGradient(
                    colors: [Color.blue.opacity(0.12), Color.cyan.opacity(0.06)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 16)
            )

            if !sceneDashboard.scenes.isEmpty {
                HStack {
                    Text("Recommended scenes")
                        .font(.headline)
                    Spacer()
                    Button("View all") { sceneSection = .scenes }
                        .buttonStyle(.borderless)
                }
                VStack(spacing: 0) {
                    ForEach(sceneDashboard.scenes.prefix(4)) { scene in
                        sceneRow(scene)
                        if scene.id != sceneDashboard.scenes.prefix(4).last?.id {
                            Divider()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .padding(22)
        .frame(maxWidth: 900, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private var sceneLibraryView: some View {
        let scenes = viewModel.dashboard?.sceneFluency.scenes ?? []
        return VStack(alignment: .leading, spacing: 14) {
            Text("Your work scenes")
                .font(.title2.weight(.semibold))
            Text("Ranked by due reviews, current mastery, and evidence from your conversations.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if scenes.isEmpty {
                ContentUnavailableView(
                    "No scenes yet",
                    systemImage: "bubble.left.and.exclamationmark.bubble.right",
                    description: Text("Analyze recent chats to create your scene library.")
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(scenes) { scene in
                        sceneRow(scene)
                        if scene.id != scenes.last?.id { Divider() }
                    }
                }
                .padding(.horizontal, 16)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .padding(22)
        .frame(maxWidth: 900, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private var phrasebookView: some View {
        let patterns = viewModel.dashboard?.sceneFluency.patterns ?? []
        return VStack(alignment: .leading, spacing: 14) {
            Text("Personal phrasebook")
                .font(.title2.weight(.semibold))
            Text("Reusable sentence frames and professional collocations from your own work scenes.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if patterns.isEmpty {
                ContentUnavailableView(
                    "No patterns yet",
                    systemImage: "text.book.closed",
                    description: Text("Analyze recent chats to build your phrasebook.")
                )
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(patterns) { pattern in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(pattern.pattern)
                                    .font(.headline)
                                    .textSelection(.enabled)
                                Spacer()
                                Text(pattern.lifecycle.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(pattern.meaningZH)
                                .font(.callout)
                            Text(pattern.example)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            if !pattern.collocations.isEmpty {
                                Text(pattern.collocations.joined(separator: "  ·  "))
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                                    .textSelection(.enabled)
                            }
                            HStack {
                                Text(pattern.sceneTitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Practice") {
                                    viewModel.startOrResumeSceneSession(sceneID: pattern.sceneID)
                                }
                                .buttonStyle(.borderless)
                                .disabled(
                                    viewModel.isWorking || !viewModel.hasAPIKey
                                        || !canStartScenePractice(sceneID: pattern.sceneID)
                                )
                            }
                        }
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
            }
        }
        .padding(22)
        .frame(maxWidth: 900, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private var independentProgressView: some View {
        let dashboard = viewModel.dashboard
        let weaknessMastery = dashboard?.knowledgePoints.isEmpty == false
            ? (dashboard?.knowledgePoints.map(\.mastery).reduce(0, +) ?? 0)
                / Double(dashboard?.knowledgePoints.count ?? 1)
            : 0
        let scene = dashboard?.sceneFluency ?? .empty
        return VStack(alignment: .leading, spacing: 16) {
            Text("Independent learning progress")
                .font(.title2.weight(.semibold))
            Text("Both tracks share chat evidence, but their mastery and review schedules never overwrite each other.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 16) {
                progressPanel(
                    title: "Weakness Practice",
                    mastery: weaknessMastery,
                    itemCount: dashboard?.knowledgePoints.count ?? 0,
                    dueCount: dashboard?.knowledgePoints.filter {
                        $0.dueAt.map { $0 <= Date() } ?? false
                    }.count ?? 0,
                    color: .orange
                )
                progressPanel(
                    title: "Scene Fluency",
                    mastery: scene.mastery,
                    itemCount: scene.patterns.count,
                    dueCount: scene.duePatternCount,
                    color: .blue
                )
            }
        }
        .padding(22)
        .frame(maxWidth: 900, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func sceneMetric(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.title2.weight(.semibold))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    private func sceneRow(_ scene: SceneSnapshot) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(scene.title).font(.headline)
                Text("\(scene.patterns.count) patterns · \(scene.dueCount) due")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ProgressView(value: scene.mastery)
                .frame(width: 110)
            Text("\(Int((scene.mastery * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .frame(width: 38, alignment: .trailing)
            Button("Practice") {
                viewModel.startOrResumeSceneSession(sceneID: scene.id)
            }
            .buttonStyle(.borderless)
            .disabled(
                viewModel.isWorking || !viewModel.hasAPIKey
                    || !canStartScenePractice(sceneID: scene.id)
            )
        }
        .padding(.vertical, 13)
    }

    private func progressPanel(
        title: String,
        mastery: Double,
        itemCount: Int,
        dueCount: Int,
        color: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text("\(Int((mastery * 100).rounded()))%")
                .font(.largeTitle.weight(.semibold))
                .foregroundStyle(color)
            ProgressView(value: mastery).tint(color)
            LabeledContent("Tracked items", value: "\(itemCount)")
            LabeledContent("Due now", value: "\(dueCount)")
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var readyView: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let completed = viewModel.dashboard?.latestCompletedSession,
               !completed.summary.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Last practice saved", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                    Text(completed.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }

            VStack(alignment: .leading, spacing: 12) {
                Label("Practise something you actually say", systemImage: "bubble.left.and.text.bubble.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("Review what is due, then learn something new")
                    .font(.title2.weight(.semibold))
                Text(
                    "Each daily plan mixes spaced review with new material from your chats. "
                        + "A skill gets at most two batches a day; if it is still difficult, it comes back on a later day."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)

                if !viewModel.hasAPIKey {
                    SettingsLink {
                        Label("Open shared API settings", systemImage: "key.fill")
                    }
                    .buttonStyle(.borderedProminent)
                } else if canStartWeaknessPractice {
                    Button {
                        viewModel.startOrResumeSession()
                    } label: {
                        if viewModel.isWorking {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Start practising", systemImage: "play.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(viewModel.isWorking || viewModel.isSyncing)
                } else {
                    doneForTodayLabel
                    if hasEarlyWeaknessReview {
                        Button {
                            viewModel.startOrResumeSession(allowEarlyReview: true)
                        } label: {
                            if viewModel.isWorking {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(
                                    "Practise ahead of schedule",
                                    systemImage: "clock.arrow.circlepath"
                                )
                            }
                        }
                        .disabled(viewModel.isWorking || viewModel.isSyncing)
                    }
                }
            }
            .padding(22)
            .background(
                LinearGradient(
                    colors: [Color.orange.opacity(0.12), Color.pink.opacity(0.06)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 16)
            )
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .frame(maxWidth: 860, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func practiceView(_ session: LearningSessionSnapshot) -> some View {
        let batch = currentBatch(in: session)
        let completedRounds = LearningEngine.completedBatchCount(in: session)
        let currentRound = completedRounds + (batch.allSatisfy { $0.grade != nil } ? 0 : 1)
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        currentRound > 1
                            ? "Strengthening round \(currentRound)"
                            : session.focusPlanKind.title
                    )
                        .font(.title2.weight(.semibold))
                    Text(
                        currentRound > 1
                            ? "Fresh variations for \(session.focusTitle)"
                            : session.focusReason
                    )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Finish") {
                    viewModel.endSession()
                }
                .buttonStyle(.borderless)
                .disabled(viewModel.isWorking)
            }

            if !batch.isEmpty {
                batchCard(batch, sceneMode: false)
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Preparing five expressions…")
                }
                .padding(24)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .frame(maxWidth: 860, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func scenePracticeView(_ session: SceneSessionSnapshot) -> some View {
        let batch = LearningEngine.currentSceneBatchAttempts(in: session)
        let completedRounds = LearningEngine.completedSceneBatchCount(in: session)
        let currentRound = completedRounds + (batch.allSatisfy { $0.grade != nil } ? 0 : 1)
        let pattern = viewModel.dashboard?.sceneFluency.patterns.first {
            $0.id == session.patternID
        }
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        currentRound > 1
                            ? "Strengthening round \(currentRound)"
                            : session.planKind.title
                    )
                    .font(.title2.weight(.semibold))
                    Text(session.sceneTitle)
                        .font(.headline)
                    if let intent = pattern?.intent, !intent.isEmpty {
                        Text(intent)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Finish") { viewModel.endSceneSession() }
                    .buttonStyle(.borderless)
                    .disabled(viewModel.isWorking)
            }

            if !batch.isEmpty {
                batchCard(batch, sceneMode: true)
                if batch.allSatisfy({ $0.grade != nil }), let pattern {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Target pattern")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(pattern.pattern)
                            .font(.headline)
                            .textSelection(.enabled)
                        Text(pattern.meaningZH)
                            .font(.callout)
                        Text(pattern.example)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(16)
                    .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Preparing five scene expressions…")
                }
                .padding(24)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .frame(maxWidth: 860, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func batchCard(
        _ batch: [LearningAttemptSnapshot],
        sceneMode: Bool
    ) -> some View {
        let isGraded = batch.allSatisfy { $0.grade != nil }
        let hasSubmittedAnswers = batch.contains { $0.answer != nil }
        let editorID = batch.first?.question.batchID ?? batch.first?.id

        return VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label(
                    isGraded ? "Batch feedback" : "Complete all five, then check once",
                    systemImage: isGraded ? "checkmark.seal.fill" : "square.stack.3d.up.fill"
                )
                .font(.headline)
                Spacer()
                Text("\(batch.count) expressions")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isGraded {
                batchResultSummary(batch, sceneMode: sceneMode)

                ForEach(Array(batch.enumerated()), id: \.element.id) { index, attempt in
                    gradedExpression(attempt, index: index)
                }

                HStack {
                    Button("Finish for now") {
                        if sceneMode {
                            viewModel.endSceneSession()
                        } else {
                            viewModel.endSession()
                        }
                    }
                    .disabled(viewModel.isWorking)

                    Spacer()

                    if let followUp = batchFollowUp(for: batch, sceneMode: sceneMode),
                       !followUp.canRetry, !followUp.hasNextFocus {
                        doneForTodayLabel
                    } else {
                        Button {
                            if sceneMode {
                                viewModel.continueSceneSession()
                            } else {
                                viewModel.continueSession()
                            }
                        } label: {
                            if viewModel.isWorking {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(
                                    continueButtonTitle(for: batch, sceneMode: sceneMode),
                                    systemImage: continueButtonIcon(for: batch, sceneMode: sceneMode)
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(viewModel.isWorking)
                    }
                }
            } else if hasSubmittedAnswers {
                ForEach(Array(batch.enumerated()), id: \.element.id) { index, attempt in
                    submittedExpression(attempt, index: index)
                }

                HStack(spacing: 10) {
                    if viewModel.isWorking {
                        ProgressView()
                    }
                    Text(
                        viewModel.isWorking
                            ? "Checking all five expressions together…"
                            : "Your batch is saved and still needs to be checked."
                    )
                    .foregroundStyle(.secondary)
                    Spacer()
                    if !viewModel.isWorking {
                        Button("Retry checking") {
                            if sceneMode {
                                viewModel.startOrResumeSceneSession()
                            } else {
                                viewModel.startOrResumeSession()
                            }
                        }
                    }
                }
                .padding(.vertical, 20)
            } else {
                LearningBatchEditor(
                    batch: batch,
                    isWorking: viewModel.isWorking,
                    draftStore: answerDraftStore,
                    onReplace: {
                        if sceneMode {
                            viewModel.replaceSceneBatch()
                        } else {
                            viewModel.replaceBatch()
                        }
                    },
                    onSubmit: { answers in
                        if sceneMode {
                            viewModel.submitSceneBatch(answers)
                        } else {
                            viewModel.submitBatch(answers)
                        }
                    }
                )
                .id(editorID)
            }
        }
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.09))
        }
    }

    private func batchResultSummary(
        _ batch: [LearningAttemptSnapshot],
        sceneMode: Bool
    ) -> some View {
        let successfulCount = successfulCount(in: batch)
        let weaknessSession = viewModel.dashboard?.activeSession
        let sceneSession = viewModel.dashboard?.sceneFluency.activeSession
        let followUp = batchFollowUp(for: batch, sceneMode: sceneMode)
        let decision = followUp?.decision ?? .retryToday
        let canRetry = followUp?.canRetry ?? false
        let nextReview: Date? = if sceneMode {
            sceneSession.flatMap { session in
                viewModel.dashboard?.sceneFluency.patterns.first {
                    $0.id == session.patternID
                }?.dueAt
            }
        } else {
            weaknessSession?.focusKnowledgePointID.flatMap { focusID in
                viewModel.dashboard?.knowledgePoints.first { $0.id == focusID }?.dueAt
            }
        }
        let nextReviewText = nextReview.map {
            " Next review: \($0.formatted(date: .abbreviated, time: .omitted))."
        } ?? ""
        let message: String
        let color: Color
        let icon: String
        if decision == .passed {
            message = "\(successfulCount)/\(batch.count) passed. This is today's pass, "
                + "not permanent mastery; Learn will bring it back after a delay."
                + nextReviewText
            color = .green
            icon = "calendar.badge.checkmark"
        } else if decision.isNeutral {
            let abstained = batch.filter { $0.grade?.verdict == .ungradable }.count
            message = "\(abstained) of \(batch.count) answers could not be judged reliably, "
                + "so this batch does not count for or against you. "
                + (canRetry
                    ? "You can take one more batch on this skill today."
                    : "This skill comes back on a later day.")
            color = .blue
            icon = "questionmark.circle"
        } else if canRetry {
            message = "\(successfulCount)/\(batch.count) passed. You can take one more batch "
                + "on this skill today, with fresh variations that target the issues above."
            color = .orange
            icon = "arrow.triangle.2.circlepath"
        } else {
            message = "\(successfulCount)/\(batch.count) passed. That is enough on this skill "
                + "for today; it comes back on a later day."
                + nextReviewText
            color = .orange
            icon = "calendar.badge.clock"
        }
        return Label(message, systemImage: icon)
            .font(.callout.weight(.medium))
            .foregroundStyle(color)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
    }

    private func successfulCount(
        in batch: [LearningAttemptSnapshot]
    ) -> Int {
        batch.filter(LearningPracticePolicy.isSuccessful).count
    }

    private struct BatchFollowUp {
        let decision: LearningBatchDecision
        let canRetry: Bool
        let hasNextFocus: Bool
    }

    /// What the engine will do on Continue, read from the same recorded
    /// decision and daily plan that the engine uses.
    private func batchFollowUp(
        for batch: [LearningAttemptSnapshot],
        sceneMode: Bool
    ) -> BatchFollowUp? {
        guard let dashboard = viewModel.dashboard else { return nil }
        let reviews: [LearningBatchReviewSnapshot]
        let focusKey: String
        if sceneMode {
            guard let session = dashboard.sceneFluency.activeSession else { return nil }
            reviews = session.batchReviews
            focusKey = LearningDailyPractice.sceneKey(session.patternID)
        } else {
            guard let session = dashboard.activeSession else { return nil }
            reviews = session.batchReviews
            focusKey = LearningDailyPractice.weaknessKey(
                session.focusKnowledgePointID ?? LearningTaxonomy.fallback.id
            )
        }
        guard let decision = LearningPracticePolicy.decision(
            for: batch,
            reviews: reviews
        ) else {
            return nil
        }
        return BatchFollowUp(
            decision: decision,
            canRetry: LearningPracticePolicy.canRetry(
                decision: decision,
                focusKey: focusKey,
                dailyPractice: dashboard.dailyPractice
            ),
            hasNextFocus: sceneMode
                ? LearningPracticePolicy.sceneCandidates(in: dashboard).hasScheduled
                : LearningPracticePolicy.hasScheduledWeaknessFocus(in: dashboard)
        )
    }

    private var canStartWeaknessPractice: Bool {
        viewModel.dashboard.map {
            LearningPracticePolicy.hasScheduledWeaknessFocus(in: $0)
        } ?? true
    }

    private var hasEarlyWeaknessReview: Bool {
        viewModel.dashboard.map {
            !LearningPracticePolicy.weaknessCandidates(in: $0).early.isEmpty
        } ?? false
    }

    /// A scene the learner picks may also be practised before it is due.
    private func canStartScenePractice(sceneID: String?) -> Bool {
        guard let dashboard = viewModel.dashboard else { return true }
        let candidates = LearningPracticePolicy.sceneCandidates(
            in: dashboard,
            sceneID: sceneID
        )
        return candidates.hasScheduled || (sceneID != nil && !candidates.early.isEmpty)
    }

    private var doneForTodayLabel: some View {
        let usedAllFocuses = viewModel.dashboard?.dailyPractice.remainingFocusSlots == 0
        return Label(
            usedAllFocuses
                ? "Done for today. You have practised today's \(LearningDailyPractice.focusLimit) skills."
                : "Done for today. Nothing else is due.",
            systemImage: "checkmark.circle.fill"
        )
        .font(.callout.weight(.medium))
        .foregroundStyle(.green)
    }

    private func continueButtonTitle(
        for batch: [LearningAttemptSnapshot],
        sceneMode: Bool
    ) -> String {
        batchFollowUp(for: batch, sceneMode: sceneMode)?.canRetry == true
            ? "Try one more batch"
            : "Continue today's plan"
    }

    private func continueButtonIcon(
        for batch: [LearningAttemptSnapshot],
        sceneMode: Bool
    ) -> String {
        batchFollowUp(for: batch, sceneMode: sceneMode)?.canRetry == true
            ? "arrow.triangle.2.circlepath"
            : "arrow.right"
    }

    private func submittedExpression(
        _ attempt: LearningAttemptSnapshot,
        index: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            expressionPrompt(attempt, index: index)
            feedbackSection(title: "Your expression") {
                Text(attempt.answer ?? "")
                    .textSelection(.enabled)
            }
        }
        .padding(16)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    private func gradedExpression(
        _ attempt: LearningAttemptSnapshot,
        index: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            expressionPrompt(attempt, index: index)
            if let grade = attempt.grade {
                feedbackView(grade, answer: attempt.answer ?? "")
            }
        }
        .padding(16)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    private func expressionPrompt(
        _ attempt: LearningAttemptSnapshot,
        index: Int
    ) -> some View {
        LearningExpressionPrompt(attempt: attempt, index: index)
    }

    private func currentBatch(
        in session: LearningSessionSnapshot
    ) -> [LearningAttemptSnapshot] {
        guard let batchID = session.attempts.last?.question.batchID else {
            return []
        }
        return session.attempts.filter {
            $0.question.batchID == batchID
        }.sorted {
            ($0.question.batchIndex ?? 0) < ($1.question.batchIndex ?? 0)
        }
    }

    private func feedbackView(
        _ grade: AnswerGradedPayload,
        answer: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(grade.verdict.title, systemImage: verdictIcon(grade.verdict))
                .font(.headline)
                .foregroundStyle(verdictColor(grade.verdict))

            feedbackSection(title: "Your expression") {
                Text(answer)
                    .textSelection(.enabled)
            }

            if !grade.correctedAnswer.isEmpty {
                feedbackSection(title: "Recommended expression") {
                    Text(grade.correctedAnswer)
                        .textSelection(.enabled)
                }
                .padding(12)
                .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }

            if !grade.alternativeAnswers.isEmpty {
                feedbackSection(title: "Natural alternatives") {
                    ForEach(Array(grade.alternativeAnswers.enumerated()), id: \.offset) { _, answer in
                        Text("• \(answer)")
                            .textSelection(.enabled)
                    }
                }
            }

            if !grade.issues.isEmpty {
                feedbackSection(title: "Key issues") {
                    ForEach(Array(grade.issues.enumerated()), id: \.offset) { _, issue in
                        Label(issue, systemImage: "smallcircle.filled.circle")
                            .font(.callout)
                    }
                }
            }

            if !grade.patterns.isEmpty {
                feedbackSection(title: "Useful sentence patterns") {
                    ForEach(Array(grade.patterns.enumerated()), id: \.offset) { _, pattern in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(pattern.pattern)
                                .font(.body.weight(.semibold))
                                .textSelection(.enabled)
                            Text(pattern.meaningZH)
                                .font(.callout)
                            Text(pattern.example)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }

            feedbackSection(title: "Focused explanation") {
                if grade.keyExplanationsZH.isEmpty {
                    Text(grade.explanationZH)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                } else {
                    ForEach(Array(grade.keyExplanationsZH.enumerated()), id: \.offset) { _, point in
                        Text("• \(point)")
                            .lineSpacing(3)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(16)
        .background(verdictColor(grade.verdict).opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(verdictColor(grade.verdict).opacity(0.16))
        }
    }

    private func feedbackSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
            if viewModel.canRetryUnconfirmedRequest {
                Button("Retry (may start a second request)") {
                    viewModel.retryUnconfirmedRequest()
                }
                .controlSize(.small)
                .disabled(viewModel.isWorking)
            }
            Button {
                viewModel.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    private func verdictColor(_ verdict: LearningVerdict) -> Color {
        switch verdict {
        case .correct: .green
        case .acceptable: .blue
        case .needsImprovement: .orange
        case .incorrect: .red
        case .ungradable: .secondary
        }
    }

    private func verdictIcon(_ verdict: LearningVerdict) -> String {
        switch verdict {
        case .correct: "checkmark.circle.fill"
        case .acceptable: "checkmark.seal.fill"
        case .needsImprovement: "pencil.circle.fill"
        case .incorrect: "xmark.circle.fill"
        case .ungradable: "questionmark.circle.fill"
        }
    }
}
