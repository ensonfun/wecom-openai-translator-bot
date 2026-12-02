import Foundation

public actor LearningEngine {
    public static let expressionBatchSize = 5
    public static let automaticHistorySyncThreshold = 50
    public static let passingBatchScore = 4

    private let historyStore: ChatHistoryStore
    private let learningStore: LearningStore
    private let client: OpenAIClient
    private let diagnosticLogger: DiagnosticLogger
    private let loadPrompt: @Sendable (PromptKind) -> String

    public init(
        historyStore: ChatHistoryStore = ChatHistoryStore(),
        learningStore: LearningStore = LearningStore(),
        client: OpenAIClient = OpenAIClient(),
        diagnosticLogger: DiagnosticLogger = .shared,
        loadPrompt: @escaping @Sendable (PromptKind) -> String = { $0.storedPrompt() }
    ) {
        self.historyStore = historyStore
        self.learningStore = learningStore
        self.client = client
        self.diagnosticLogger = diagnosticLogger
        self.loadPrompt = loadPrompt
    }

    private func configuredPrompt(
        _ kind: PromptKind,
        version: String
    ) -> (instructions: String, version: String) {
        let instructions = loadPrompt(kind)
        let promptVersion = instructions == kind.defaultPrompt
            ? version
            : "\(version):\(PromptFingerprint.make(instructions))"
        return (instructions, promptVersion)
    }

    public func loadDashboard() throws -> LearningDashboard {
        try learningStore.dashboard()
    }

    public func pendingHistoryTurnCount() throws -> Int {
        try pendingHistoryTurns().count
    }

    public static func shouldAutomaticallySync(
        pendingTurnCount: Int
    ) -> Bool {
        pendingTurnCount >= automaticHistorySyncThreshold
    }

    public static func stableSceneID(for title: String) -> String {
        stableIdentifier(prefix: "scene", value: title)
    }

    public static func stableScenePatternID(sceneID: String, pattern: String) -> String {
        stableIdentifier(prefix: "pattern", value: "\(sceneID)|\(pattern)")
    }

    public func syncHistory(
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningSyncResult {
        let syncID = UUID()
        let sourceTurns = try historyStore.learningSourceTurns()
        let pending = try pendingHistoryTurns(sourceTurns: sourceTurns)
        let alreadyAnalyzedCount = sourceTurns.count - pending.count
        diagnosticLogger.event(
            "learning_sync_started",
            component: "learn",
            operationID: syncID,
            details: [
                "source_turn_count": .integer(sourceTurns.count),
                "already_analyzed_count": .integer(alreadyAnalyzedCount),
                "pending_turn_count": .integer(pending.count),
                "model": .string(profile.model),
                "reasoning_effort": .string(profile.reasoningEffort.rawValue)
            ]
        )
        guard !pending.isEmpty else {
            diagnosticLogger.event(
                "learning_sync_finished",
                component: "learn",
                operationID: syncID,
                details: [
                    "analyzed_turn_count": .integer(0),
                    "evidence_count": .integer(0)
                ]
            )
            return LearningSyncResult(analyzedTurnCount: 0, evidenceCount: 0)
        }

        let prompt = configuredPrompt(
            .historyAnalyzer,
            version: LearningPromptContracts.analyzerVersion
        )
        var analyzedCount = 0
        var evidenceCount = 0
        var scenePatternCount = 0
        for batch in pending.chunked(into: 8) {
            try Task.checkCancellation()
            let result = try await analyze(
                batch,
                baseInstructions: prompt.instructions,
                apiKey: apiKey,
                profile: profile,
                operationID: syncID
            )
            let byID = Dictionary(uniqueKeysWithValues: result.turns.map { ($0.turnID, $0) })
            let expected = Set(batch.map(\.id))
            guard Set(byID.keys) == expected else {
                throw LearningStoreError.invalidModelOutput(
                    "The analyzer did not return every source turn exactly once."
                )
            }

            var events: [PendingLearningEvent] = []
            for source in batch {
                guard let analyzed = byID[source.id] else { continue }
                let isEligible = analyzed.isProficiencyEvidence
                    && (analyzed.inputLanguage == .english || analyzed.inputLanguage == .mixed)
                    && (source.mode == .correct || source.mode == .slack)
                var acceptedEvidence = 0

                for (index, evidence) in analyzed.evidence.enumerated() {
                    guard let definition = LearningTaxonomy.definition(
                        for: evidence.knowledgePointID
                    ), definition.dimension.isTrainable else {
                        continue
                    }
                    if [.error, .correctUsage].contains(evidence.kind), !isEligible {
                        continue
                    }

                    let eventType: LearningEventType
                    switch evidence.kind {
                    case .error:
                        eventType = .errorEvidenceObserved
                    case .correctUsage:
                        eventType = .correctUsageObserved
                    case .learningInterest:
                        eventType = .learningInterestObserved
                    case .level:
                        eventType = .levelEvidenceObserved
                    }
                    let payload = EvidenceObservedPayload(
                        evidenceID: UUID(),
                        sourceTurnID: source.id,
                        sourceMode: source.mode,
                        sourceOrigin: source.origin,
                        inputLanguage: analyzed.inputLanguage,
                        isProficiencyEvidence: isEligible,
                        knowledgePointID: definition.id,
                        title: definition.title,
                        dimension: definition.dimension,
                        severity: evidence.severity,
                        confidence: min(1, max(0, evidence.confidence)),
                        communicationImpact: min(
                            1,
                            max(0, evidence.communicationImpact)
                        ),
                        sourceExcerpt: Self.sanitizeExcerpt(evidence.sourceExcerpt),
                        correctedForm: String(evidence.correctedForm.prefix(300)),
                        explanationZH: String(evidence.explanationZH.prefix(600))
                    )
                    events.append(
                        try PendingLearningEvent(
                            type: eventType,
                            knowledgePointID: definition.id,
                            sourceTurnID: source.id,
                            correlationID: source.id,
                            idempotencyKey: [
                                "evidence",
                                source.id.uuidString,
                                LearningPromptContracts.analyzerVersion,
                                String(index),
                                eventType.rawValue
                            ].joined(separator: ":"),
                            producer: "history_analyzer",
                            model: profile.model,
                            reasoningEffort: profile.reasoningEffort,
                            promptVersion: prompt.version,
                            payload: payload
                        )
                    )
                    acceptedEvidence += 1
                }

                let completion = SourceTurnAnalysisCompletedPayload(
                    sourceTurnID: source.id,
                    inputLanguage: analyzed.inputLanguage,
                    isProficiencyEvidence: isEligible,
                    analyzerVersion: LearningPromptContracts.analyzerVersion,
                    evidenceCount: acceptedEvidence
                )
                events.append(
                    try PendingLearningEvent(
                        type: .sourceTurnAnalysisCompleted,
                        sourceTurnID: source.id,
                        correlationID: source.id,
                        idempotencyKey: [
                            "analysis",
                            source.id.uuidString,
                            LearningPromptContracts.analyzerVersion
                        ].joined(separator: ":"),
                        producer: "history_analyzer",
                        model: profile.model,
                        reasoningEffort: profile.reasoningEffort,
                        promptVersion: prompt.version,
                        payload: completion
                    )
                )
                analyzedCount += 1
                evidenceCount += acceptedEvidence
            }

            for scenePattern in result.scenePatterns {
                let sceneID = Self.stableSceneID(for: scenePattern.sceneTitle)
                let patternID = Self.stableScenePatternID(
                    sceneID: sceneID,
                    pattern: scenePattern.pattern
                )
                let payload = ScenePatternObservedPayload(
                    patternID: patternID,
                    sceneID: sceneID,
                    sceneTitle: scenePattern.sceneTitle,
                    intent: scenePattern.intent,
                    pattern: scenePattern.pattern,
                    meaningZH: scenePattern.meaningZH,
                    example: scenePattern.example,
                    collocations: scenePattern.collocations,
                    sourceTurnIDs: scenePattern.sourceTurnIDs,
                    importance: scenePattern.importance
                )
                events.append(
                    try PendingLearningEvent(
                        type: .scenePatternObserved,
                        correlationID: syncID,
                        idempotencyKey: [
                            "scene-pattern",
                            patternID,
                            scenePattern.sourceTurnIDs
                                .map(\.uuidString)
                                .sorted()
                                .joined(separator: ","),
                            LearningPromptContracts.analyzerVersion
                        ].joined(separator: ":"),
                        producer: "history_analyzer",
                        model: profile.model,
                        reasoningEffort: profile.reasoningEffort,
                        promptVersion: prompt.version,
                        payload: payload
                    )
                )
                scenePatternCount += 1
            }
            try learningStore.append(events)
            diagnosticLogger.event(
                "learning_analysis_batch_persisted",
                component: "learn",
                operationID: syncID,
                details: [
                    "turn_ids": .strings(batch.map { $0.id.uuidString }),
                    "event_count": .integer(events.count),
                    "batch_evidence_count": .integer(
                        events.filter {
                            $0.type != .sourceTurnAnalysisCompleted
                        }.count
                    )
                ]
            )
        }
        diagnosticLogger.event(
            "learning_sync_finished",
            component: "learn",
            operationID: syncID,
            details: [
                "analyzed_turn_count": .integer(analyzedCount),
                "evidence_count": .integer(evidenceCount),
                "scene_pattern_count": .integer(scenePatternCount)
            ]
        )
        return LearningSyncResult(
            analyzedTurnCount: analyzedCount,
            evidenceCount: evidenceCount,
            scenePatternCount: scenePatternCount
        )
    }

    private func pendingHistoryTurns(
        sourceTurns: [LearningSourceTurn]? = nil
    ) throws -> [LearningSourceTurn] {
        let sourceTurns = try sourceTurns ?? historyStore.learningSourceTurns()
        let analyzedIDs = try learningStore.analyzedTurnIDs()
        return sourceTurns.filter { !analyzedIDs.contains($0.id) }
    }

    public func startOrResumeSession(
        apiKey: String,
        profile: OpenAIModelProfile,
        allowEarlyReview: Bool = false
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        if let session = dashboard.activeSession {
            let hasLegacyQuestion = session.attempts.contains {
                $0.question.type.isLegacy || $0.question.batchID == nil
            }
            let hasLegacyFocus = session.focusKnowledgePointID.map {
                !LearningTaxonomy.isTrainable($0)
            } ?? false
            let hasLegacyPerQuestionScoring = session.attempts.contains {
                $0.grade?.countsTowardMastery == true
            }
            if hasLegacyQuestion || hasLegacyFocus || hasLegacyPerQuestionScoring {
                _ = try complete(
                    session: session,
                    outcome: .userEnded,
                    summary: "The previous exercise was saved and closed when Learn upgraded its review schedule."
                )
                return try await startOrResumeSession(
                    apiKey: apiKey,
                    profile: profile,
                    allowEarlyReview: allowEarlyReview
                )
            }
            diagnosticLogger.event(
                "learning_session_resumed",
                component: "learn",
                operationID: session.id,
                details: [
                    "attempt_count": .integer(session.attempts.count),
                    "focus_knowledge_point_id": .string(
                        session.focusKnowledgePointID ?? ""
                    )
                ]
            )
            return try await recover(
                session: session,
                apiKey: apiKey,
                profile: profile
            )
        }

        guard let planned = try plannedFocus(
            in: dashboard,
            allowEarlyReview: allowEarlyReview
        ) else {
            logDailyPlanComplete(dashboard, track: "weakness")
            return dashboard
        }
        let focus = planned.focus
        let sessionID = UUID()
        let startedAt = Date()
        let reason = Self.focusReason(focus, planKind: planned.kind)
        let startPayload = LearningSessionStartedPayload(
            sessionID: sessionID,
            startedAt: startedAt
        )
        let focusPayload = SessionFocusSelectedPayload(
            sessionID: sessionID,
            knowledgePointID: focus.id,
            title: focus.title,
            reason: reason,
            planKind: planned.kind
        )
        try learningStore.append([
            try PendingLearningEvent(
                type: .learningSessionStarted,
                sessionID: sessionID,
                correlationID: sessionID,
                idempotencyKey: "session:\(sessionID.uuidString):started",
                producer: "tutor",
                payload: startPayload
            ),
            try PendingLearningEvent(
                type: .sessionFocusSelected,
                sessionID: sessionID,
                knowledgePointID: focus.id,
                correlationID: sessionID,
                idempotencyKey: "session:\(sessionID.uuidString):focus",
                producer: "planner",
                payload: focusPayload
            )
        ])
        diagnosticLogger.event(
            "learning_session_started",
            component: "learn",
            operationID: sessionID,
            details: [
                "focus_knowledge_point_id": .string(focus.id),
                "focus_title": .string(focus.title),
                "focus_reason": .string(reason),
                "plan_kind": .string(planned.kind.rawValue),
                "mastery": .double(focus.mastery),
                "lifecycle": .string(focus.lifecycle.rawValue)
            ]
        )
        return try await generateQuestionBatch(
            sessionID: sessionID,
            apiKey: apiKey,
            profile: profile
        )
    }

    public func requestHint() throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.activeSession,
              let attempt = session.attempts.last,
              !attempt.skipped,
              attempt.grade == nil else {
            throw LearningStoreError.missingQuestion
        }
        if !attempt.hintUsed {
            let payload = HintRequestedPayload(
                sessionID: session.id,
                questionID: attempt.question.id
            )
            try learningStore.append(
                PendingLearningEvent(
                    type: .hintRequested,
                    sessionID: session.id,
                    knowledgePointID: session.focusKnowledgePointID,
                    correlationID: session.id,
                    idempotencyKey: "hint:\(attempt.question.id.uuidString)",
                    producer: "learner",
                    payload: payload
                )
            )
            diagnosticLogger.event(
                "learning_hint_requested",
                component: "learn",
                operationID: session.id,
                details: [
                    "question_id": .string(attempt.question.id.uuidString),
                    "hint": .string(attempt.question.hint)
                ]
            )
        }
        return try learningStore.dashboard()
    }

    public func submitAnswers(
        _ answers: [UUID: String],
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.activeSession else {
            throw LearningStoreError.missingQuestion
        }
        let attempts = Self.currentBatchAttempts(in: session).filter { !$0.skipped }
        guard attempts.count == Self.expressionBatchSize,
              attempts.contains(where: { $0.grade == nil }) else {
            throw LearningStoreError.missingQuestion
        }

        var submittedEvents: [PendingLearningEvent] = []
        var submittedQuestionIDs: [String] = []
        for (index, attempt) in attempts.enumerated() where attempt.answer == nil {
            let trimmed = (answers[attempt.question.id] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw LearningStoreError.incompleteAnswers(index + 1)
            }
            let answerID = UUID()
            let payload = AnswerSubmittedPayload(
                answerID: answerID,
                sessionID: session.id,
                questionID: attempt.question.id,
                answer: trimmed,
                submittedAt: Date()
            )
            submittedEvents.append(
                try PendingLearningEvent(
                    type: .answerSubmitted,
                    sessionID: session.id,
                    knowledgePointID: attempt.question.knowledgePointID,
                    correlationID: session.id,
                    idempotencyKey: "answer:\(answerID.uuidString)",
                    producer: "learner",
                    payload: payload
                )
            )
            submittedQuestionIDs.append(attempt.question.id.uuidString)
        }
        if !submittedEvents.isEmpty {
            try learningStore.append(submittedEvents)
            diagnosticLogger.event(
                "learning_answer_batch_submitted",
                component: "learn",
                operationID: session.id,
                details: [
                    "question_ids": .strings(submittedQuestionIDs),
                    "answer_count": .integer(submittedEvents.count)
                ]
            )
        }
        return try await gradePendingBatch(
            sessionID: session.id,
            apiKey: apiKey,
            profile: profile
        )
    }

    public func continueSession(
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.activeSession else {
            throw LearningStoreError.missingSession
        }
        let batch = Self.currentBatchAttempts(in: session).filter { !$0.skipped }
        guard !batch.isEmpty else {
            return try await generateQuestionBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        if batch.allSatisfy({ $0.answer != nil }),
           batch.contains(where: { $0.grade == nil }) {
            return try await gradePendingBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        guard batch.allSatisfy({ $0.grade != nil }) else {
            return dashboard
        }
        let successfulCount = Self.successfulCount(in: batch)
        let focusKey = LearningDailyPractice.weaknessKey(
            session.focusKnowledgePointID ?? LearningTaxonomy.fallback.id
        )
        let decision = LearningPracticePolicy.decision(
            for: batch,
            reviews: session.batchReviews
        ) ?? .retryToday
        if LearningPracticePolicy.canRetry(
            decision: decision,
            focusKey: focusKey,
            dailyPractice: dashboard.dailyPractice
        ) {
            diagnosticLogger.event(
                "learning_reinforcement_started",
                component: "learn",
                operationID: session.id,
                details: [
                    "successful_count": .integer(successfulCount),
                    "completed_batch_count": .integer(
                        Self.completedBatchCount(in: session)
                    ),
                    "batch_decision": .string(decision.rawValue),
                    "knowledge_point_id": .string(
                        session.focusKnowledgePointID ?? ""
                    )
                ]
            )
            return try await generateQuestionBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        // Keep the feedback on screen when today's plan has nothing left.
        guard LearningPracticePolicy.hasScheduledWeaknessFocus(in: dashboard) else {
            logDailyPlanComplete(dashboard, track: "weakness")
            return dashboard
        }
        _ = try complete(
            session: session,
            outcome: decision == .passed ? .goodForToday : .needsReview,
            summary: decision == .passed
                ? "本轮 \(successfulCount)/\(batch.count) 通过；这只代表今天掌握，系统会按间隔再次复习。"
                : Self.deferredSummary
        )
        return try await startOrResumeSession(apiKey: apiKey, profile: profile)
    }

    public func replaceBatch(
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.activeSession else {
            throw LearningStoreError.missingQuestion
        }
        let attempts = Self.currentBatchAttempts(in: session).filter {
            !$0.skipped && $0.grade == nil
        }
        guard !attempts.isEmpty else {
            throw LearningStoreError.missingQuestion
        }
        guard dashboard.dailyPractice.canPractise(
            LearningDailyPractice.weaknessKey(
                session.focusKnowledgePointID ?? LearningTaxonomy.fallback.id
            )
        ) else {
            throw LearningStoreError.dailyPlanComplete
        }
        let events = try attempts.map { attempt in
            try PendingLearningEvent(
                type: .questionSkipped,
                sessionID: session.id,
                knowledgePointID: attempt.question.knowledgePointID,
                correlationID: session.id,
                idempotencyKey: "skip:\(attempt.question.id.uuidString)",
                producer: "learner",
                payload: QuestionSkippedPayload(
                    sessionID: session.id,
                    questionID: attempt.question.id
                )
            )
        }
        try learningStore.append(events)
        diagnosticLogger.event(
            "learning_question_batch_replaced",
            component: "learn",
            operationID: session.id,
            details: [
                "question_ids": .strings(attempts.map { $0.question.id.uuidString }),
                "question_count": .integer(attempts.count)
            ]
        )
        return try await generateQuestionBatch(
            sessionID: session.id,
            apiKey: apiKey,
            profile: profile
        )
    }

    public func endSession() throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.activeSession else {
            return dashboard
        }
        let outcome = LearningPracticePolicy.sessionOutcome(
            afterFinishing: LearningPracticePolicy.decision(
                for: Self.currentBatchAttempts(in: session),
                reviews: session.batchReviews
            ),
            focusKey: LearningDailyPractice.weaknessKey(
                session.focusKnowledgePointID ?? LearningTaxonomy.fallback.id
            ),
            dailyPractice: dashboard.dailyPractice
        )
        return try complete(
            session: session,
            outcome: outcome,
            summary: outcome == .needsReview
                ? Self.deferredSummary
                : "本次学习已结束，所有已完成的练习都已保存。"
        )
    }

    public func startOrResumeSceneSession(
        apiKey: String,
        profile: OpenAIModelProfile,
        sceneID: String? = nil
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        if let session = dashboard.sceneFluency.activeSession {
            return try await recoverSceneSession(
                session: session,
                apiKey: apiKey,
                profile: profile
            )
        }
        guard let planned = try plannedScenePattern(
            in: dashboard,
            preferredSceneID: sceneID
        ) else {
            logDailyPlanComplete(dashboard, track: "scene")
            return dashboard
        }
        let sessionID = UUID()
        let startedAt = Date()
        let payload = SceneSessionStartedPayload(
            sessionID: sessionID,
            sceneID: planned.pattern.sceneID,
            sceneTitle: planned.pattern.sceneTitle,
            patternID: planned.pattern.id,
            pattern: planned.pattern.pattern,
            planKind: planned.kind,
            startedAt: startedAt
        )
        try learningStore.append(
            PendingLearningEvent(
                type: .sceneSessionStarted,
                sessionID: sessionID,
                correlationID: sessionID,
                idempotencyKey: "scene-session:\(sessionID.uuidString):started",
                producer: "scene_planner",
                payload: payload
            )
        )
        diagnosticLogger.event(
            "scene_learning_session_started",
            component: "learn",
            operationID: sessionID,
            details: [
                "scene_id": .string(planned.pattern.sceneID),
                "pattern_id": .string(planned.pattern.id),
                "pattern": .string(planned.pattern.pattern),
                "plan_kind": .string(planned.kind.rawValue)
            ]
        )
        return try await generateSceneQuestionBatch(
            sessionID: sessionID,
            apiKey: apiKey,
            profile: profile
        )
    }

    public func submitSceneAnswers(
        _ answers: [UUID: String],
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.sceneFluency.activeSession else {
            throw LearningStoreError.missingQuestion
        }
        let attempts = Self.currentSceneBatchAttempts(in: session).filter { !$0.skipped }
        guard attempts.count == Self.expressionBatchSize,
              attempts.contains(where: { $0.grade == nil }) else {
            throw LearningStoreError.missingQuestion
        }
        var events: [PendingLearningEvent] = []
        for (index, attempt) in attempts.enumerated() where attempt.answer == nil {
            let answer = (answers[attempt.question.id] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !answer.isEmpty else {
                throw LearningStoreError.incompleteAnswers(index + 1)
            }
            let answerID = UUID()
            events.append(
                try PendingLearningEvent(
                    type: .sceneAnswerSubmitted,
                    sessionID: session.id,
                    correlationID: session.id,
                    idempotencyKey: "scene-answer:\(answerID.uuidString)",
                    producer: "learner",
                    payload: AnswerSubmittedPayload(
                        answerID: answerID,
                        sessionID: session.id,
                        questionID: attempt.question.id,
                        answer: answer,
                        submittedAt: Date()
                    )
                )
            )
        }
        try learningStore.append(events)
        return try await gradePendingSceneBatch(
            sessionID: session.id,
            apiKey: apiKey,
            profile: profile
        )
    }

    public func continueSceneSession(
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.sceneFluency.activeSession else {
            throw LearningStoreError.missingSession
        }
        let batch = Self.currentSceneBatchAttempts(in: session).filter { !$0.skipped }
        if batch.isEmpty {
            return try await generateSceneQuestionBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        if batch.allSatisfy({ $0.answer != nil }),
           batch.contains(where: { $0.grade == nil }) {
            return try await gradePendingSceneBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        guard batch.allSatisfy({ $0.grade != nil }) else { return dashboard }
        let successfulCount = Self.successfulCount(in: batch)
        let decision = LearningPracticePolicy.decision(
            for: batch,
            reviews: session.batchReviews
        ) ?? .retryToday
        if LearningPracticePolicy.canRetry(
            decision: decision,
            focusKey: LearningDailyPractice.sceneKey(session.patternID),
            dailyPractice: dashboard.dailyPractice
        ) {
            return try await generateSceneQuestionBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        guard LearningPracticePolicy.sceneCandidates(in: dashboard).hasScheduled else {
            logDailyPlanComplete(dashboard, track: "scene")
            return dashboard
        }
        _ = try completeSceneSession(
            session: session,
            outcome: decision == .passed ? .goodForToday : .needsReview,
            summary: decision == .passed
                ? "本轮 \(successfulCount)/\(batch.count) 通过；该句式会按照间隔计划再次出现。"
                : Self.deferredSummary
        )
        return try await startOrResumeSceneSession(apiKey: apiKey, profile: profile)
    }

    public func replaceSceneBatch(
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.sceneFluency.activeSession else {
            throw LearningStoreError.missingQuestion
        }
        let attempts = Self.currentSceneBatchAttempts(in: session).filter {
            !$0.skipped && $0.grade == nil
        }
        guard !attempts.isEmpty else { throw LearningStoreError.missingQuestion }
        guard dashboard.dailyPractice.canPractise(
            LearningDailyPractice.sceneKey(session.patternID)
        ) else {
            throw LearningStoreError.dailyPlanComplete
        }
        try learningStore.append(
            try attempts.map { attempt in
                try PendingLearningEvent(
                    type: .sceneQuestionSkipped,
                    sessionID: session.id,
                    correlationID: session.id,
                    idempotencyKey: "scene-skip:\(attempt.question.id.uuidString)",
                    producer: "learner",
                    payload: QuestionSkippedPayload(
                        sessionID: session.id,
                        questionID: attempt.question.id
                    )
                )
            }
        )
        return try await generateSceneQuestionBatch(
            sessionID: session.id,
            apiKey: apiKey,
            profile: profile
        )
    }

    public func endSceneSession() throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.sceneFluency.activeSession else { return dashboard }
        let outcome = LearningPracticePolicy.sessionOutcome(
            afterFinishing: LearningPracticePolicy.decision(
                for: Self.currentSceneBatchAttempts(in: session),
                reviews: session.batchReviews
            ),
            focusKey: LearningDailyPractice.sceneKey(session.patternID),
            dailyPractice: dashboard.dailyPractice
        )
        return try completeSceneSession(
            session: session,
            outcome: outcome,
            summary: outcome == .needsReview
                ? Self.deferredSummary
                : "本次场景练习已结束，所有已完成内容都已保存。"
        )
    }

    public func resetProgress() throws -> LearningDashboard {
        try learningStore.startNewEpoch(keepExtractedEvidence: true)
        diagnosticLogger.event(
            "learning_progress_reset",
            level: .warning,
            component: "learn"
        )
        return try learningStore.dashboard()
    }

    public func deleteAllLearningData() throws -> LearningDashboard {
        try learningStore.deleteAllLearningData()
        diagnosticLogger.event(
            "learning_data_deleted",
            level: .warning,
            component: "learn"
        )
        return try learningStore.dashboard()
    }

    public func rebuildProfile() throws -> LearningDashboard {
        try learningStore.rebuildProjections()
        diagnosticLogger.event(
            "learning_profile_rebuilt",
            component: "learn"
        )
        return try learningStore.dashboard()
    }

    public func exportEvents(to destinationURL: URL) throws {
        try learningStore.exportEvents(to: destinationURL)
        diagnosticLogger.event(
            "learning_events_exported",
            component: "learn",
            details: ["destination": .string(destinationURL.path)]
        )
    }

    private func recover(
        session: LearningSessionSnapshot,
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let batch = Self.currentBatchAttempts(in: session).filter { !$0.skipped }
        guard !batch.isEmpty else {
            return try await generateQuestionBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        if batch.allSatisfy({ $0.answer != nil }),
           batch.contains(where: { $0.grade == nil }) {
            return try await gradePendingBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        return try learningStore.dashboard()
    }

    private func recoverSceneSession(
        session: SceneSessionSnapshot,
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let batch = Self.currentSceneBatchAttempts(in: session).filter { !$0.skipped }
        guard !batch.isEmpty else {
            return try await generateSceneQuestionBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        if batch.allSatisfy({ $0.answer != nil }),
           batch.contains(where: { $0.grade == nil }) {
            return try await gradePendingSceneBatch(
                sessionID: session.id,
                apiKey: apiKey,
                profile: profile
            )
        }
        return try learningStore.dashboard()
    }

    private func generateSceneQuestionBatch(
        sessionID: UUID,
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.sceneFluency.activeSession,
              session.id == sessionID,
              let focus = dashboard.sceneFluency.patterns.first(where: {
                  $0.id == session.patternID
              }) else {
            throw LearningStoreError.missingSession
        }
        let currentBatch = Self.currentSceneBatchAttempts(in: session)
        if currentBatch.contains(where: { !$0.skipped && $0.grade == nil }) {
            return dashboard
        }
        guard dashboard.dailyPractice.canPractise(
            LearningDailyPractice.sceneKey(focus.id)
        ) else {
            throw LearningStoreError.dailyPlanComplete
        }
        let completedBatchCount = Self.completedSceneBatchCount(in: session)
        let isReinforcement = completedBatchCount > 0
        let recentFeedback = currentBatch.compactMap { attempt -> String? in
            guard let grade = attempt.grade else { return nil }
            let issues = grade.issues.joined(separator: "; ")
            return issues.isEmpty ? grade.explanationZH : issues
        }
        let input = SceneQuestionGenerationInput(
            batchSize: Self.expressionBatchSize,
            sceneID: focus.sceneID,
            sceneTitle: focus.sceneTitle,
            communicationIntent: focus.intent,
            targetPattern: focus.pattern,
            meaningZH: focus.meaningZH,
            example: focus.example,
            collocations: focus.collocations,
            practiceMode: isReinforcement ? "reinforcement" : session.planKind.rawValue,
            reinforcementRound: completedBatchCount + 1,
            recentBatchFeedback: recentFeedback,
            recentPrompts: session.attempts.suffix(10).map { $0.question.prompt }
        )
        let prompt = configuredPrompt(
            .sceneQuestionGenerator,
            version: LearningPromptContracts.sceneQuestionVersion
        )
        let generated: GeneratedLearningQuestionBatch = try await client.structuredResponse(
            apiKey: apiKey,
            model: profile.model,
            reasoningEffort: profile.reasoningEffort,
            instructions: prompt.instructions,
            input: try encodeInput(input),
            schemaName: "scene_fluency_question_batch",
            schema: LearningPromptContracts.questionBatchSchema,
            maxOutputTokens: profile.maxOutputTokens,
            diagnosticContext: DiagnosticRequestContext(
                flow: "learning_scene_question_batch_generation",
                operationID: session.id,
                details: [
                    "scene_id": .string(focus.sceneID),
                    "pattern_id": .string(focus.id),
                    "batch_size": .integer(Self.expressionBatchSize),
                    "reinforcement_round": .integer(completedBatchCount + 1)
                ]
            ),
            outputType: GeneratedLearningQuestionBatch.self
        )
        let normalizedPrompts = generated.questions.map {
            $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard generated.questions.count == Self.expressionBatchSize,
              Set(normalizedPrompts).count == Self.expressionBatchSize,
              generated.questions.allSatisfy({
                  $0.type == .chineseToEnglish
                      && !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && !$0.rubric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else {
            throw LearningStoreError.invalidModelOutput(
                "The scene batch did not contain five distinct expression exercises."
            )
        }
        let batchID = UUID()
        let questions = generated.questions.enumerated().map { index, question in
            QuestionPresentedPayload(
                id: UUID(),
                sessionID: session.id,
                ordinal: session.attempts.count + index + 1,
                knowledgePointID: focus.id,
                generated: question,
                batchID: batchID,
                batchIndex: index
            )
        }
        try learningStore.append(
            try questions.map { question in
                try PendingLearningEvent(
                    type: .sceneQuestionPresented,
                    sessionID: session.id,
                    correlationID: session.id,
                    idempotencyKey: [
                        "scene-question",
                        session.id.uuidString,
                        batchID.uuidString,
                        String(question.batchIndex ?? 0),
                        LearningPromptContracts.sceneQuestionVersion
                    ].joined(separator: ":"),
                    producer: "scene_question_generator",
                    model: profile.model,
                    reasoningEffort: profile.reasoningEffort,
                    promptVersion: prompt.version,
                    payload: question
                )
            }
        )
        return try learningStore.dashboard()
    }

    private func gradePendingSceneBatch(
        sessionID: UUID,
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.sceneFluency.activeSession,
              session.id == sessionID,
              let focus = dashboard.sceneFluency.patterns.first(where: {
                  $0.id == session.patternID
              }) else {
            throw LearningStoreError.missingSession
        }
        let attempts = Self.currentSceneBatchAttempts(in: session).filter { !$0.skipped }
        let pending = attempts.filter { $0.grade == nil }
        let reinforcementRound = Self.completedSceneBatchCount(in: session) + 1
        guard attempts.count == Self.expressionBatchSize,
              !pending.isEmpty,
              let batchID = attempts.first?.question.batchID,
              pending.allSatisfy({ $0.answerID != nil && $0.answer != nil }) else {
            throw LearningStoreError.invalidModelOutput(
                "All scene expressions must be saved before grading."
            )
        }
        let references = pending.enumerated().map { index, attempt in
            ("q\(index + 1)", attempt)
        }
        let questionIDs = Dictionary(
            uniqueKeysWithValues: references.map { ($0.0, $0.1.question.id) }
        )
        let input = SceneAnswerGradingBatchInput(
            sceneTitle: focus.sceneTitle,
            communicationIntent: focus.intent,
            targetPattern: focus.pattern,
            meaningZH: focus.meaningZH,
            collocations: focus.collocations,
            answers: references.compactMap { reference, attempt in
                guard let answer = attempt.answer else { return nil }
                return AnswerGradingInput(
                    questionID: reference,
                    knowledgePointID: focus.id,
                    questionType: attempt.question.type.rawValue,
                    prompt: attempt.question.prompt,
                    context: attempt.question.context,
                    rubric: attempt.question.rubric,
                    referenceAnswer: attempt.question.referenceAnswer,
                    learnerAnswer: answer,
                    hintUsed: false
                )
            }
        )
        let prompt = configuredPrompt(
            .sceneAnswerGrader,
            version: LearningPromptContracts.sceneGraderVersion
        )
        let generated: GeneratedLearningGradeWireBatch = try await client.structuredResponse(
            apiKey: apiKey,
            model: profile.model,
            reasoningEffort: profile.reasoningEffort,
            instructions: prompt.instructions,
            input: try encodeInput(input),
            schemaName: "scene_fluency_answer_grade_batch",
            schema: LearningPromptContracts.gradeBatchSchema(
                questionIDs: references.map(\.0)
            ),
            maxOutputTokens: profile.maxOutputTokens,
            diagnosticContext: DiagnosticRequestContext(
                flow: "learning_scene_answer_batch_grading",
                operationID: session.id,
                details: [
                    "scene_id": .string(focus.sceneID),
                    "pattern_id": .string(focus.id),
                    "answer_count": .integer(pending.count)
                ]
            ),
            outputType: GeneratedLearningGradeWireBatch.self
        )
        var generatedByID: [UUID: GeneratedLearningGrade] = [:]
        for item in generated.grades {
            guard let questionID = questionIDs[item.questionID],
                  generatedByID[questionID] == nil else {
                throw LearningStoreError.invalidModelOutput(
                    "The scene grader returned an unknown or duplicate question ID."
                )
            }
            generatedByID[questionID] = item.grade
        }
        guard Set(generatedByID.keys) == Set(pending.map { $0.question.id }) else {
            throw LearningStoreError.invalidModelOutput(
                "The scene grader did not return every expression exactly once."
            )
        }
        let completedAt = Date()
        var successfulCount = 0
        var abstainedCount = 0
        var events: [PendingLearningEvent] = []
        for attempt in pending {
            guard let answerID = attempt.answerID,
                  let generatedGrade = generatedByID[attempt.question.id] else { continue }
            let confidence = min(1, max(0, generatedGrade.confidence))
            let verdict = confidence < 0.35 ? LearningVerdict.ungradable : generatedGrade.verdict
            if verdict == .ungradable {
                abstainedCount += 1
            }
            let demonstrated = verdict == .ungradable ? false : generatedGrade.targetDemonstrated
            if demonstrated && (verdict == .correct || verdict == .acceptable) {
                successfulCount += 1
            }
            let grade = AnswerGradedPayload(
                gradeID: UUID(),
                sessionID: session.id,
                questionID: attempt.question.id,
                answerID: answerID,
                knowledgePointID: focus.id,
                questionType: .chineseToEnglish,
                usedHint: false,
                isRetry: reinforcementRound > 1,
                verdict: verdict,
                confidence: confidence,
                targetDemonstrated: demonstrated,
                correctedAnswer: String(generatedGrade.correctedAnswer.prefix(600)),
                explanationZH: String(generatedGrade.explanationZH.prefix(1_200)),
                issues: generatedGrade.issues.prefix(8).map { String($0.prefix(300)) },
                followUp: verdict == .ungradable ? .variation : generatedGrade.followUp,
                gradedAt: completedAt,
                alternativeAnswers: generatedGrade.alternativeAnswers.prefix(2).map {
                    String($0.prefix(600))
                },
                patterns: generatedGrade.patterns.prefix(4).map {
                    LearningSentencePattern(
                        pattern: String($0.pattern.prefix(200)),
                        meaningZH: String($0.meaningZH.prefix(300)),
                        example: String($0.example.prefix(500))
                    )
                },
                keyExplanationsZH: generatedGrade.keyExplanationsZH.prefix(3).map {
                    String($0.prefix(600))
                },
                countsTowardMastery: false
            )
            events.append(
                try PendingLearningEvent(
                    type: .sceneAnswerGraded,
                    occurredAt: completedAt,
                    sessionID: session.id,
                    correlationID: session.id,
                    causationID: answerID,
                    idempotencyKey: [
                        "scene-grade",
                        answerID.uuidString,
                        LearningPromptContracts.sceneGraderVersion
                    ].joined(separator: ":"),
                    producer: "scene_answer_grader",
                    model: profile.model,
                    reasoningEffort: profile.reasoningEffort,
                    promptVersion: prompt.version,
                    payload: grade
                )
            )
        }
        let outcome = Self.batchOutcome(
            successfulCount: successfulCount,
            completedBatchCount: reinforcementRound
        )
        events.append(
            try PendingLearningEvent(
                type: .sceneBatchReviewCompleted,
                occurredAt: completedAt,
                sessionID: session.id,
                correlationID: session.id,
                idempotencyKey: "scene-batch-review:\(session.id.uuidString):\(batchID.uuidString)",
                producer: "scene_scheduler",
                payload: SceneBatchReviewCompletedPayload(
                    sessionID: session.id,
                    batchID: batchID,
                    sceneID: focus.sceneID,
                    patternID: focus.id,
                    successfulCount: successfulCount,
                    questionCount: attempts.count,
                    reinforcementRound: reinforcementRound,
                    outcome: outcome,
                    completedAt: completedAt,
                    abstainedCount: abstainedCount,
                    decision: LearningPracticePolicy.batchDecision(
                        successfulCount: successfulCount,
                        abstainedCount: abstainedCount,
                        gradedBatchesToday: dashboard.dailyPractice.gradedBatchCount(
                            LearningDailyPractice.sceneKey(focus.id)
                        ) + 1
                    )
                )
            )
        )
        try learningStore.append(events)
        return try learningStore.dashboard()
    }

    private func completeSceneSession(
        session: SceneSessionSnapshot,
        outcome: LearningSessionCompletedPayload.Outcome,
        summary: String
    ) throws -> LearningDashboard {
        let payload = LearningSessionCompletedPayload(
            sessionID: session.id,
            outcome: outcome,
            summary: summary,
            completedAt: Date()
        )
        try learningStore.append(
            PendingLearningEvent(
                type: .sceneSessionCompleted,
                sessionID: session.id,
                correlationID: session.id,
                idempotencyKey: "scene-session:\(session.id.uuidString):completed",
                producer: "scene_tutor",
                payload: payload
            )
        )
        return try learningStore.dashboard()
    }

    private func plannedScenePattern(
        in dashboard: LearningDashboard,
        preferredSceneID: String?
    ) throws -> (pattern: ScenePatternSnapshot, kind: LearningSessionPlanKind)? {
        guard dashboard.sceneFluency.patterns.contains(where: {
            preferredSceneID == nil || $0.sceneID == preferredSceneID
        }) else {
            throw LearningStoreError.invalidModelOutput(
                "No scene patterns are available yet. Analyze your recent chats first."
            )
        }
        let candidates = LearningPracticePolicy.sceneCandidates(
            in: dashboard,
            sceneID: preferredSceneID
        )
        let due = candidates.due.sorted(by: Self.sceneReviewPriority)
        let newPatterns = candidates.newMaterial.sorted(by: Self.sceneNewPriority)
        let counts = try todayScenePlanCounts()
        if let duePattern = due.first {
            if Self.shouldIntroduceNewMaterial(
                reviewSessionsToday: counts.review,
                newMaterialSessionsToday: counts.newMaterial,
                hasNewMaterial: !newPatterns.isEmpty
            ), let newPattern = newPatterns.first {
                return (newPattern, .newMaterial)
            }
            return (duePattern, .dueReview)
        }
        if let newPattern = newPatterns.first {
            return (newPattern, .newMaterial)
        }
        // Practising before the due date is only for a scene the learner picked.
        guard preferredSceneID != nil else { return nil }
        return candidates.early.sorted(by: Self.sceneReviewPriority).first.map {
            ($0, .dueReview)
        }
    }

    private func todayScenePlanCounts() throws -> (review: Int, newMaterial: Int) {
        let events = try learningStore.loadEvents()
        guard let epoch = events.last?.learnerEpoch else { return (0, 0) }
        let startOfDay = Calendar.current.startOfDay(for: Date())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var review = 0
        var newMaterial = 0
        for event in events where event.learnerEpoch == epoch
            && event.type == .sceneSessionStarted
            && event.occurredAt >= startOfDay {
            guard let data = event.payloadJSON.data(using: .utf8),
                  let payload = try? decoder.decode(SceneSessionStartedPayload.self, from: data)
            else { continue }
            if payload.planKind == .dueReview { review += 1 } else { newMaterial += 1 }
        }
        return (review, newMaterial)
    }

    private func analyze(
        _ turns: [LearningSourceTurn],
        baseInstructions: String,
        apiKey: String,
        profile: OpenAIModelProfile,
        operationID: UUID
    ) async throws -> HistoryAnalysisResult {
        let references = turns.enumerated().map { index, turn in
            ("t\(index + 1)", turn)
        }
        let turnIDsByReference = Dictionary(
            uniqueKeysWithValues: references.map { ($0.0, $0.1.id) }
        )
        let input = HistoryAnalysisInput(
            taxonomyVersion: LearningTaxonomy.version,
            turns: references.map { reference, turn in
                HistoryAnalysisTurnInput(
                    turnID: reference,
                    mode: turn.mode.rawValue,
                    userText: String(turn.userText.prefix(4_000)),
                    assistantText: turn.assistantText.map { String($0.prefix(5_000)) }
                )
            }
        )
        let turnReferences = references.map(\.0)
        let encodedInput = try encodeInput(input)
        var previousValidationFailure: String?
        for semanticAttempt in 1...2 {
            let instructions: String
            if let previousValidationFailure {
                instructions = baseInstructions + """


                The previous response was structurally valid but failed batch coverage validation:
                \(previousValidationFailure)
                Return exactly \(turnReferences.count) turns items now, one for each of:
                \(turnReferences.joined(separator: ", ")).
                Include a turns item with an empty evidence array even when a source is unrelated or unusable.
                Do not omit, duplicate, rename, or reorder these turn_id values.
                """
            } else {
                instructions = baseInstructions
            }
            let generated: HistoryAnalysisWireResult = try await client.structuredResponse(
                apiKey: apiKey,
                model: profile.model,
                reasoningEffort: profile.reasoningEffort,
                instructions: instructions,
                input: encodedInput,
                schemaName: "english_history_analysis",
                schema: LearningPromptContracts.historyAnalysisSchema(
                    turnIDs: turnReferences
                ),
                maxOutputTokens: profile.maxOutputTokens,
                diagnosticContext: DiagnosticRequestContext(
                    flow: "learning_history_analysis",
                    operationID: operationID,
                    details: [
                        "turn_ids": .strings(turns.map { $0.id.uuidString }),
                        "turn_references": .strings(turnReferences),
                        "turn_count": .integer(turns.count),
                        "semantic_attempt": .integer(semanticAttempt)
                    ]
                ),
                outputType: HistoryAnalysisWireResult.self
            )

            do {
                return try Self.resolveHistoryAnalysis(
                    generated,
                    turnIDsByReference: turnIDsByReference
                )
            } catch LearningStoreError.invalidModelOutput(let message) {
                diagnosticLogger.event(
                    "learning_history_semantic_validation_failed",
                    level: semanticAttempt == 1 ? .warning : .error,
                    component: "learn",
                    operationID: operationID,
                    details: [
                        "semantic_attempt": .integer(semanticAttempt),
                        "will_retry": .boolean(semanticAttempt == 1),
                        "expected_turn_references": .strings(turnReferences),
                        "returned_turn_references": .strings(generated.turns.map(\.turnID)),
                        "validation_failure": .string(message)
                    ]
                )
                guard semanticAttempt == 1 else {
                    throw LearningStoreError.invalidModelOutput(
                        message
                            + " The app retried once, but the second response "
                            + "still did not cover the batch exactly once."
                    )
                }
                previousValidationFailure = message
            }
        }
        throw LearningStoreError.invalidModelOutput(
            "The analyzer did not return every source turn exactly once."
        )
    }

    private static func resolveHistoryAnalysis(
        _ generated: HistoryAnalysisWireResult,
        turnIDsByReference: [String: UUID]
    ) throws -> HistoryAnalysisResult {
        var resolved: [AnalyzedTurn] = []
        var seenReferences: Set<String> = []
        for item in generated.turns {
            guard let turnID = turnIDsByReference[item.turnID] else {
                throw LearningStoreError.invalidModelOutput(
                    "The analyzer returned an unknown turn ID: \(item.turnID)."
                )
            }
            guard seenReferences.insert(item.turnID).inserted else {
                throw LearningStoreError.invalidModelOutput(
                    "The analyzer returned a duplicate turn ID: \(item.turnID)."
                )
            }
            resolved.append(
                AnalyzedTurn(
                    turnID: turnID,
                    inputLanguage: item.inputLanguage,
                    isProficiencyEvidence: item.isProficiencyEvidence,
                    evidence: item.evidence
                )
            )
        }
        guard seenReferences == Set(turnIDsByReference.keys) else {
            throw LearningStoreError.invalidModelOutput(
                "The analyzer did not return every source turn exactly once."
            )
        }
        var resolvedScenePatterns: [AnalyzedScenePattern] = []
        for item in generated.scenePatterns.prefix(4) {
            let sourceTurnIDs = item.sourceTurnIDs.compactMap { turnIDsByReference[$0] }
            guard !sourceTurnIDs.isEmpty,
                  sourceTurnIDs.count == Set(item.sourceTurnIDs).count,
                  !item.sceneTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !item.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            resolvedScenePatterns.append(
                AnalyzedScenePattern(
                    sceneTitle: item.sceneTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                    intent: item.intent.trimmingCharacters(in: .whitespacesAndNewlines),
                    pattern: item.pattern.trimmingCharacters(in: .whitespacesAndNewlines),
                    meaningZH: item.meaningZH.trimmingCharacters(in: .whitespacesAndNewlines),
                    example: Self.sanitizeScenarioText(item.example),
                    collocations: item.collocations,
                    sourceTurnIDs: sourceTurnIDs,
                    importance: item.importance
                )
            )
        }
        return HistoryAnalysisResult(
            turns: resolved,
            scenePatterns: resolvedScenePatterns
        )
    }

    private func generateQuestionBatch(
        sessionID: UUID,
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.activeSession, session.id == sessionID else {
            throw LearningStoreError.missingSession
        }
        let currentBatch = Self.currentBatchAttempts(in: session)
        if currentBatch.contains(where: { !$0.skipped && $0.grade == nil }) {
            return dashboard
        }
        let focusID = session.focusKnowledgePointID ?? LearningTaxonomy.fallback.id
        guard dashboard.dailyPractice.canPractise(
            LearningDailyPractice.weaknessKey(focusID)
        ) else {
            throw LearningStoreError.dailyPlanComplete
        }
        let focus = dashboard.knowledgePoints.first(where: { $0.id == focusID })
            ?? Self.diagnosticFocus
        let requestedType = LearningQuestionType.chineseToEnglish
        let completedBatchCount = Self.completedBatchCount(in: session)
        let isReinforcement = completedBatchCount > 0
        let practiceMode = isReinforcement
            ? "reinforcement"
            : session.focusPlanKind.rawValue
        let recentBatchFeedback = currentBatch.compactMap { attempt -> String? in
            guard let grade = attempt.grade else { return nil }
            let issueText = grade.issues.joined(separator: "; ")
            return [
                issueText.isEmpty ? grade.explanationZH : issueText,
                grade.correctedAnswer.isEmpty
                    ? nil
                    : "Recommended: \(grade.correctedAnswer)"
            ]
            .compactMap { $0 }
            .joined(separator: " | ")
        }
        let recentScenarios = try historyStore.learningSourceTurns()
            .filter { $0.assistantText?.isEmpty == false }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(12)
            .map {
                QuestionScenarioInput(
                    turnID: $0.id.uuidString,
                    mode: $0.mode.rawValue,
                    userText: Self.sanitizeScenarioText($0.userText),
                    assistantText: $0.assistantText.map(Self.sanitizeScenarioText)
                )
            }
        let request = QuestionGenerationInput(
            batchSize: Self.expressionBatchSize,
            knowledgePointID: focus.id,
            knowledgePointTitle: focus.title,
            dimension: focus.dimension.rawValue,
            mastery: focus.mastery,
            lifecycle: focus.lifecycle.rawValue,
            requestedType: requestedType.rawValue,
            sanitizedEvidence: focus.sourceExcerpt,
            previousCorrection: focus.correctedForm,
            explanationZH: focus.explanationZH,
            practiceMode: practiceMode,
            reinforcementRound: isReinforcement ? completedBatchCount + 1 : 1,
            recentBatchFeedback: recentBatchFeedback,
            recentScenarios: recentScenarios,
            recentPrompts: session.attempts.suffix(10).map { $0.question.prompt }
        )
        let prompt = configuredPrompt(
            .questionGenerator,
            version: LearningPromptContracts.questionVersion
        )
        let generated: GeneratedLearningQuestionBatch = try await client.structuredResponse(
            apiKey: apiKey,
            model: profile.model,
            reasoningEffort: profile.reasoningEffort,
            instructions: prompt.instructions,
            input: try encodeInput(request),
            schemaName: "english_learning_question_batch",
            schema: LearningPromptContracts.questionBatchSchema,
            maxOutputTokens: profile.maxOutputTokens,
            diagnosticContext: DiagnosticRequestContext(
                flow: "learning_question_batch_generation",
                operationID: session.id,
                details: [
                    "knowledge_point_id": .string(focus.id),
                    "question_type": .string(requestedType.rawValue),
                    "batch_size": .integer(Self.expressionBatchSize),
                    "practice_mode": .string(practiceMode),
                    "reinforcement_round": .integer(
                        isReinforcement ? completedBatchCount + 1 : 1
                    )
                ]
            ),
            outputType: GeneratedLearningQuestionBatch.self
        )
        let normalizedPrompts = generated.questions.map {
            $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard generated.questions.count == Self.expressionBatchSize,
              Set(normalizedPrompts).count == Self.expressionBatchSize,
              generated.questions.allSatisfy({
                  $0.type == requestedType
                      && !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && !$0.rubric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else {
            throw LearningStoreError.invalidModelOutput(
                "The generated batch did not contain \(Self.expressionBatchSize) distinct expression exercises."
            )
        }
        let batchID = UUID()
        let questions = generated.questions.enumerated().map { index, generatedQuestion in
            QuestionPresentedPayload(
                id: UUID(),
                sessionID: session.id,
                ordinal: session.attempts.count + index + 1,
                knowledgePointID: focus.id,
                generated: generatedQuestion,
                batchID: batchID,
                batchIndex: index
            )
        }
        let events = try questions.map { question in
            try PendingLearningEvent(
                type: .questionPresented,
                sessionID: session.id,
                knowledgePointID: focus.id,
                correlationID: session.id,
                idempotencyKey: [
                    "question",
                    session.id.uuidString,
                    batchID.uuidString,
                    String(question.batchIndex ?? 0),
                    LearningPromptContracts.questionVersion
                ].joined(separator: ":"),
                producer: "question_generator",
                model: profile.model,
                reasoningEffort: profile.reasoningEffort,
                promptVersion: prompt.version,
                payload: question
            )
        }
        try learningStore.append(events)
        diagnosticLogger.event(
            "learning_question_batch_presented",
            component: "learn",
            operationID: session.id,
            details: [
                "batch_id": .string(batchID.uuidString),
                "question_ids": .strings(questions.map { $0.id.uuidString }),
                "question_count": .integer(questions.count),
                "knowledge_point_id": .string(focus.id),
                "prompts": .strings(questions.map(\.prompt))
            ]
        )
        return try learningStore.dashboard()
    }

    private func gradePendingBatch(
        sessionID: UUID,
        apiKey: String,
        profile: OpenAIModelProfile
    ) async throws -> LearningDashboard {
        let dashboard = try learningStore.dashboard()
        guard let session = dashboard.activeSession, session.id == sessionID else {
            throw LearningStoreError.missingSession
        }
        let attempts = Self.currentBatchAttempts(in: session).filter { !$0.skipped }
        let pending = attempts.filter { $0.grade == nil }
        let completedBatchCount = Self.completedBatchCount(in: session)
        let reinforcementRound = completedBatchCount + 1
        guard attempts.count == Self.expressionBatchSize,
              !pending.isEmpty,
              let batchID = attempts.first?.question.batchID,
              let knowledgePointID = session.focusKnowledgePointID,
              pending.allSatisfy({ $0.answerID != nil && $0.answer != nil }) else {
            throw LearningStoreError.invalidModelOutput(
                "All expressions in the batch must be saved before grading."
            )
        }

        let references = pending.enumerated().map { index, attempt in
            ("q\(index + 1)", attempt)
        }
        let questionIDsByReference = Dictionary(
            uniqueKeysWithValues: references.map { ($0.0, $0.1.question.id) }
        )
        let input = AnswerGradingBatchInput(
            answers: references.compactMap { reference, attempt in
                guard let answer = attempt.answer else { return nil }
                return AnswerGradingInput(
                    questionID: reference,
                    knowledgePointID: attempt.question.knowledgePointID,
                    questionType: attempt.question.type.rawValue,
                    prompt: attempt.question.prompt,
                    context: attempt.question.context,
                    rubric: attempt.question.rubric,
                    referenceAnswer: attempt.question.referenceAnswer,
                    learnerAnswer: answer,
                    hintUsed: attempt.hintUsed
                )
            }
        )
        let prompt = configuredPrompt(.answerGrader, version: LearningPromptContracts.graderVersion)
        let generated: GeneratedLearningGradeWireBatch = try await client.structuredResponse(
            apiKey: apiKey,
            model: profile.model,
            reasoningEffort: profile.reasoningEffort,
            instructions: prompt.instructions,
            input: try encodeInput(input),
            schemaName: "english_answer_grade_batch",
            schema: LearningPromptContracts.gradeBatchSchema(
                questionIDs: references.map(\.0)
            ),
            maxOutputTokens: profile.maxOutputTokens,
            diagnosticContext: DiagnosticRequestContext(
                flow: "learning_answer_batch_grading",
                operationID: session.id,
                details: [
                    "question_ids": .strings(pending.map { $0.question.id.uuidString }),
                    "question_references": .strings(references.map(\.0)),
                    "answer_count": .integer(pending.count)
                ]
            ),
            outputType: GeneratedLearningGradeWireBatch.self
        )
        var generatedByQuestionID: [UUID: GeneratedLearningGrade] = [:]
        for item in generated.grades {
            guard let questionID = questionIDsByReference[item.questionID] else {
                throw LearningStoreError.invalidModelOutput(
                    "The grader returned an unknown question ID: \(item.questionID)."
                )
            }
            guard generatedByQuestionID[questionID] == nil else {
                throw LearningStoreError.invalidModelOutput(
                    "The grader returned a duplicate question ID."
                )
            }
            generatedByQuestionID[questionID] = item.grade
        }
        let expectedQuestionIDs = Set(pending.map { $0.question.id })
        guard Set(generatedByQuestionID.keys) == expectedQuestionIDs else {
            throw LearningStoreError.invalidModelOutput(
                "The grader did not return exactly one result for every expression."
            )
        }

        var events: [PendingLearningEvent] = []
        var verdicts: [String] = []
        var successfulCount = 0
        var abstainedCount = 0
        let completedAt = Date()
        for attempt in pending {
            guard let answerID = attempt.answerID,
                  let generatedGrade = generatedByQuestionID[attempt.question.id] else {
                continue
            }
            let normalizedConfidence = min(1, max(0, generatedGrade.confidence))
            let verdict = normalizedConfidence < 0.35
                ? LearningVerdict.ungradable
                : generatedGrade.verdict
            if verdict == .ungradable {
                abstainedCount += 1
            }
            let targetDemonstrated = verdict == .ungradable
                ? false
                : generatedGrade.targetDemonstrated
            if targetDemonstrated
                && (verdict == .correct || verdict == .acceptable) {
                successfulCount += 1
            }
            let gradeID = UUID()
            let grade = AnswerGradedPayload(
                gradeID: gradeID,
                sessionID: session.id,
                questionID: attempt.question.id,
                answerID: answerID,
                knowledgePointID: attempt.question.knowledgePointID,
                questionType: attempt.question.type,
                usedHint: attempt.hintUsed,
                isRetry: reinforcementRound > 1,
                verdict: verdict,
                confidence: normalizedConfidence,
                targetDemonstrated: targetDemonstrated,
                correctedAnswer: String(generatedGrade.correctedAnswer.prefix(600)),
                explanationZH: String(generatedGrade.explanationZH.prefix(1_200)),
                issues: generatedGrade.issues.prefix(8).map { String($0.prefix(300)) },
                followUp: verdict == .ungradable ? .variation : generatedGrade.followUp,
                gradedAt: completedAt,
                alternativeAnswers: generatedGrade.alternativeAnswers.prefix(2).map {
                    String($0.prefix(600))
                },
                patterns: generatedGrade.patterns.prefix(4).map {
                    LearningSentencePattern(
                        pattern: String($0.pattern.prefix(200)),
                        meaningZH: String($0.meaningZH.prefix(300)),
                        example: String($0.example.prefix(500))
                    )
                },
                keyExplanationsZH: generatedGrade.keyExplanationsZH.prefix(3).map {
                    String($0.prefix(600))
                },
                countsTowardMastery: false
            )
            events.append(
                try PendingLearningEvent(
                    type: .answerGraded,
                    occurredAt: completedAt,
                    sessionID: session.id,
                    knowledgePointID: attempt.question.knowledgePointID,
                    correlationID: session.id,
                    causationID: answerID,
                    idempotencyKey: [
                        "grade",
                        answerID.uuidString,
                        LearningPromptContracts.graderVersion
                    ].joined(separator: ":"),
                    producer: "answer_grader",
                    model: profile.model,
                    reasoningEffort: profile.reasoningEffort,
                    promptVersion: prompt.version,
                    payload: grade
                )
            )
            events.append(
                try PendingLearningEvent(
                    type: .explanationPresented,
                    sessionID: session.id,
                    knowledgePointID: attempt.question.knowledgePointID,
                    correlationID: session.id,
                    causationID: gradeID,
                    idempotencyKey: "explanation:\(gradeID.uuidString)",
                    producer: "tutor",
                    payload: ExplanationPresentedPayload(
                        sessionID: session.id,
                        questionID: attempt.question.id,
                        gradeID: gradeID,
                        presentedAt: Date()
                    )
                )
            )
            verdicts.append(verdict.rawValue)
        }
        let batchOutcome = Self.batchOutcome(
            successfulCount: successfulCount,
            completedBatchCount: reinforcementRound
        )
        let batchDecision = LearningPracticePolicy.batchDecision(
            successfulCount: successfulCount,
            abstainedCount: abstainedCount,
            gradedBatchesToday: dashboard.dailyPractice.gradedBatchCount(
                LearningDailyPractice.weaknessKey(knowledgePointID)
            ) + 1
        )
        events.append(
            try PendingLearningEvent(
                type: .batchReviewCompleted,
                occurredAt: completedAt,
                sessionID: session.id,
                knowledgePointID: knowledgePointID,
                correlationID: session.id,
                idempotencyKey: "batch-review:\(session.id.uuidString):\(batchID.uuidString)",
                producer: "learning_scheduler",
                payload: BatchReviewCompletedPayload(
                    sessionID: session.id,
                    batchID: batchID,
                    knowledgePointID: knowledgePointID,
                    successfulCount: successfulCount,
                    questionCount: attempts.count,
                    reinforcementRound: reinforcementRound,
                    outcome: batchOutcome,
                    completedAt: completedAt,
                    abstainedCount: abstainedCount,
                    decision: batchDecision
                )
            )
        )
        try learningStore.append(events)
        diagnosticLogger.event(
            "learning_answer_batch_graded",
            component: "learn",
            operationID: session.id,
            details: [
                "question_ids": .strings(pending.map { $0.question.id.uuidString }),
                "grade_count": .integer(pending.count),
                "verdicts": .strings(verdicts),
                "successful_count": .integer(successfulCount),
                "reinforcement_round": .integer(reinforcementRound),
                "batch_outcome": .string(batchOutcome.rawValue),
                "abstained_count": .integer(abstainedCount),
                "batch_decision": .string(batchDecision.rawValue)
            ]
        )
        return try learningStore.dashboard()
    }

    private func complete(
        session: LearningSessionSnapshot,
        outcome: LearningSessionCompletedPayload.Outcome,
        summary: String
    ) throws -> LearningDashboard {
        let payload = LearningSessionCompletedPayload(
            sessionID: session.id,
            outcome: outcome,
            summary: summary,
            completedAt: Date()
        )
        try learningStore.append(
            PendingLearningEvent(
                type: .learningSessionCompleted,
                sessionID: session.id,
                knowledgePointID: session.focusKnowledgePointID,
                correlationID: session.id,
                idempotencyKey: "session:\(session.id.uuidString):completed",
                producer: "tutor",
                payload: payload
            )
        )
        diagnosticLogger.event(
            "learning_session_completed",
            component: "learn",
            operationID: session.id,
            details: [
                "outcome": .string(outcome.rawValue),
                "summary": .string(summary),
                "attempt_count": .integer(session.attempts.count),
                "successful_attempt_count": .integer(
                    session.successfulAttemptCount
                ),
                "consecutive_failure_count": .integer(
                    session.consecutiveFailureCount
                )
            ]
        )
        return try learningStore.dashboard()
    }

    private func plannedFocus(
        in dashboard: LearningDashboard,
        allowEarlyReview: Bool = false
    ) throws -> (focus: KnowledgePointSnapshot, kind: LearningSessionPlanKind)? {
        guard dashboard.knowledgePoints.contains(where: { $0.dimension.isTrainable }) else {
            return LearningPracticePolicy.hasScheduledWeaknessFocus(in: dashboard)
                ? (Self.diagnosticFocus, .newMaterial)
                : nil
        }

        let candidates = LearningPracticePolicy.weaknessCandidates(in: dashboard)
        let dueReviews = candidates.due.sorted(by: Self.reviewPriority)
        let newMaterial = candidates.newMaterial.sorted(by: Self.newMaterialPriority)
        let counts = try todayPlanCounts()

        if let due = dueReviews.first {
            let shouldIntroduceNew = Self.shouldIntroduceNewMaterial(
                reviewSessionsToday: counts.review,
                newMaterialSessionsToday: counts.newMaterial,
                hasNewMaterial: !newMaterial.isEmpty
            )
            if shouldIntroduceNew, let newFocus = newMaterial.first {
                return (newFocus, .newMaterial)
            }
            return (due, .dueReview)
        }
        if let newFocus = newMaterial.first {
            return (newFocus, .newMaterial)
        }

        // Practising before the due date only happens when the learner asks.
        guard allowEarlyReview else { return nil }
        if let recommended = dashboard.recommendedFocus,
           candidates.early.contains(where: { $0.id == recommended.id }) {
            return (recommended, .dueReview)
        }
        return candidates.early.sorted(by: Self.reviewPriority).first.map {
            ($0, .dueReview)
        }
    }

    private func logDailyPlanComplete(_ dashboard: LearningDashboard, track: String) {
        diagnosticLogger.event(
            "learning_daily_plan_complete",
            component: "learn",
            details: [
                "track": .string(track),
                "planned_focus_count": .integer(
                    dashboard.dailyPractice.plannedFocusKeys.count
                ),
                "remaining_focus_slots": .integer(
                    dashboard.dailyPractice.remainingFocusSlots
                )
            ]
        )
    }

    private func todayPlanCounts() throws -> (review: Int, newMaterial: Int) {
        let events = try learningStore.loadEvents()
        guard let currentEpoch = events.last?.learnerEpoch else {
            return (0, 0)
        }
        let startOfDay = Calendar.current.startOfDay(for: Date())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var review = 0
        var newMaterial = 0
        for event in events where event.learnerEpoch == currentEpoch
            && event.type == .sessionFocusSelected
            && event.occurredAt >= startOfDay {
            guard let data = event.payloadJSON.data(using: .utf8),
                  let payload = try? decoder.decode(
                      SessionFocusSelectedPayload.self,
                      from: data
                  ) else {
                continue
            }
            switch payload.planKind {
            case .dueReview:
                review += 1
            case .newMaterial:
                newMaterial += 1
            }
        }
        return (review, newMaterial)
    }

    private func encodeInput<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let text = String(data: try encoder.encode(value), encoding: .utf8) else {
            throw LearningStoreError.invalidPayload
        }
        return text
    }

    private static func currentBatchAttempts(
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

    public static func currentSceneBatchAttempts(
        in session: SceneSessionSnapshot
    ) -> [LearningAttemptSnapshot] {
        guard let batchID = session.attempts.last?.question.batchID else { return [] }
        return session.attempts.filter {
            $0.question.batchID == batchID
        }.sorted {
            ($0.question.batchIndex ?? 0) < ($1.question.batchIndex ?? 0)
        }
    }

    private static let deferredSummary =
        "这个知识点今天已经练了两批，先停在这里；之后的日子会再安排复习。"

    /// The legacy `outcome` field kept for builds that predate
    /// `LearningBatchDecision`; the daily limit lives in the decision.
    public static func batchOutcome(
        successfulCount: Int,
        completedBatchCount _: Int
    ) -> LearningBatchOutcome {
        if successfulCount >= passingBatchScore {
            return .passed
        }
        return .reinforce
    }

    public static func shouldIntroduceNewMaterial(
        reviewSessionsToday: Int,
        newMaterialSessionsToday: Int,
        hasNewMaterial: Bool
    ) -> Bool {
        hasNewMaterial
            && max(0, reviewSessionsToday)
                >= 2 * (max(0, newMaterialSessionsToday) + 1)
    }

    public static func completedBatchCount(
        in session: LearningSessionSnapshot
    ) -> Int {
        let grouped = Dictionary(grouping: session.attempts.compactMap {
            attempt -> (UUID, LearningAttemptSnapshot)? in
            guard let batchID = attempt.question.batchID, !attempt.skipped else {
                return nil
            }
            return (batchID, attempt)
        }, by: \.0)
        return grouped.values.filter { entries in
            let attempts = entries.map(\.1)
            return attempts.count == expressionBatchSize
                && attempts.allSatisfy { $0.grade != nil }
        }.count
    }

    public static func completedSceneBatchCount(in session: SceneSessionSnapshot) -> Int {
        let grouped = Dictionary(grouping: session.attempts.compactMap {
            attempt -> (UUID, LearningAttemptSnapshot)? in
            guard let batchID = attempt.question.batchID, !attempt.skipped else { return nil }
            return (batchID, attempt)
        }, by: \.0)
        return grouped.values.filter { entries in
            let attempts = entries.map(\.1)
            return attempts.count == expressionBatchSize
                && attempts.allSatisfy { $0.grade != nil }
        }.count
    }

    private static func successfulCount(in batch: [LearningAttemptSnapshot]) -> Int {
        batch.filter(LearningPracticePolicy.isSuccessful).count
    }

    private static func sceneReviewPriority(
        _ lhs: ScenePatternSnapshot,
        _ rhs: ScenePatternSnapshot
    ) -> Bool {
        if lhs.lifecycle == .lapsed, rhs.lifecycle != .lapsed { return true }
        if rhs.lifecycle == .lapsed, lhs.lifecycle != .lapsed { return false }
        if lhs.dueAt != rhs.dueAt {
            return (lhs.dueAt ?? .distantFuture) < (rhs.dueAt ?? .distantFuture)
        }
        if lhs.mastery != rhs.mastery { return lhs.mastery < rhs.mastery }
        return lhs.importance > rhs.importance
    }

    private static func sceneNewPriority(
        _ lhs: ScenePatternSnapshot,
        _ rhs: ScenePatternSnapshot
    ) -> Bool {
        if lhs.importance != rhs.importance { return lhs.importance > rhs.importance }
        if lhs.sourceTurnCount != rhs.sourceTurnCount {
            return lhs.sourceTurnCount > rhs.sourceTurnCount
        }
        return lhs.lastObservedAt > rhs.lastObservedAt
    }

    private static func reviewPriority(
        _ lhs: KnowledgePointSnapshot,
        _ rhs: KnowledgePointSnapshot
    ) -> Bool {
        if lhs.lifecycle == .lapsed, rhs.lifecycle != .lapsed {
            return true
        }
        if rhs.lifecycle == .lapsed, lhs.lifecycle != .lapsed {
            return false
        }
        if lhs.dueAt != rhs.dueAt {
            return (lhs.dueAt ?? .distantFuture) < (rhs.dueAt ?? .distantFuture)
        }
        return lhs.mastery < rhs.mastery
    }

    private static func newMaterialPriority(
        _ lhs: KnowledgePointSnapshot,
        _ rhs: KnowledgePointSnapshot
    ) -> Bool {
        if lhs.realChatErrorCount != rhs.realChatErrorCount {
            return lhs.realChatErrorCount > rhs.realChatErrorCount
        }
        return lhs.mastery < rhs.mastery
    }

    private static func focusReason(
        _ focus: KnowledgePointSnapshot,
        planKind: LearningSessionPlanKind
    ) -> String {
        if planKind == .dueReview {
            if focus.lifecycle == .lapsed {
                return "This knowledge point needs retrieval practice after a recent lapse."
            }
            if let dueAt = focus.dueAt, dueAt <= Date() {
                return "This knowledge point is due for spaced review."
            }
            return "Optional maintenance practice before the next scheduled review."
        }
        if focus.realChatErrorCount > 0 {
            return "This appeared in \(focus.realChatErrorCount) recent chat"
                + (focus.realChatErrorCount == 1 ? "." : "s.")
        }
        if let dueAt = focus.dueAt, dueAt <= Date() {
            return "This knowledge point is due for review."
        }
        return "Start with a short diagnostic so the teacher can calibrate your level."
    }

    private static func sanitizeExcerpt(_ input: String) -> String {
        var result = String(input.prefix(400))
        let patterns = [
            #"https?://\S+"#,
            #"\b[A-Z]{2,10}-\d+\b"#,
            #"\b(?:sk|pk)-[A-Za-z0-9_-]{8,}\b"#
        ]
        for pattern in patterns {
            if let expression = try? NSRegularExpression(
                pattern: pattern,
                options: [.caseInsensitive]
            ) {
                let range = NSRange(result.startIndex..., in: result)
                result = expression.stringByReplacingMatches(
                    in: result,
                    options: [],
                    range: range,
                    withTemplate: "[redacted]"
                )
            }
        }
        return String(result.prefix(200))
    }

    private static func stableIdentifier(prefix: String, value: String) -> String {
        let normalized = value
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
        let slug = normalized
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .prefix(6)
            .joined(separator: "-")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return "\(prefix).\(slug.isEmpty ? "item" : slug).\(String(hash, radix: 16))"
    }

    private static func sanitizeScenarioText(_ input: String) -> String {
        var result = String(input.prefix(1_200))
        let patterns = [
            #"https?://\S+"#,
            #"\b[A-Z]{2,10}-\d+\b"#,
            #"\b(?:sk|pk)-[A-Za-z0-9_-]{8,}\b"#,
            #"\b[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}\b"#
        ]
        for pattern in patterns {
            if let expression = try? NSRegularExpression(
                pattern: pattern,
                options: [.caseInsensitive]
            ) {
                let range = NSRange(result.startIndex..., in: result)
                result = expression.stringByReplacingMatches(
                    in: result,
                    options: [],
                    range: range,
                    withTemplate: "[redacted]"
                )
            }
        }
        return String(result.prefix(700))
    }

    private static let diagnosticFocus = KnowledgePointSnapshot(
        id: LearningTaxonomy.fallback.id,
        title: LearningTaxonomy.fallback.title,
        dimension: LearningTaxonomy.fallback.dimension,
        mastery: 0.50,
        confidence: 0,
        lifecycle: .unobserved,
        weightedEvidenceCount: 0,
        realChatErrorCount: 0,
        realChatCorrectCount: 0,
        successfulAttempts: 0,
        lapseCount: 0,
        dueAt: Date(),
        lastEvidenceAt: nil,
        sourceExcerpt: "",
        correctedForm: "",
        explanationZH: ""
    )
}

private struct HistoryAnalysisInput: Encodable {
    let taxonomyVersion: Int
    let turns: [HistoryAnalysisTurnInput]

    enum CodingKeys: String, CodingKey {
        case taxonomyVersion = "taxonomy_version"
        case turns
    }
}

private struct HistoryAnalysisTurnInput: Encodable {
    let turnID: String
    let mode: String
    let userText: String
    let assistantText: String?

    enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case mode
        case userText = "user_text"
        case assistantText = "assistant_text"
    }
}

private struct HistoryAnalysisWireResult: Decodable, Sendable {
    let turns: [HistoryAnalysisWireTurn]
    let scenePatterns: [HistoryAnalysisWireScenePattern]

    enum CodingKeys: String, CodingKey {
        case turns
        case scenePatterns = "scene_patterns"
    }
}

private struct HistoryAnalysisWireTurn: Decodable, Sendable {
    let turnID: String
    let inputLanguage: LearningInputLanguage
    let isProficiencyEvidence: Bool
    let evidence: [AnalyzedEvidence]

    enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case inputLanguage = "input_language"
        case isProficiencyEvidence = "is_proficiency_evidence"
        case evidence
    }
}

private struct HistoryAnalysisWireScenePattern: Decodable, Sendable {
    let sceneTitle: String
    let intent: String
    let pattern: String
    let meaningZH: String
    let example: String
    let collocations: [String]
    let sourceTurnIDs: [String]
    let importance: Double

    enum CodingKeys: String, CodingKey {
        case sceneTitle = "scene_title"
        case intent
        case pattern
        case meaningZH = "meaning_zh"
        case example
        case collocations
        case sourceTurnIDs = "source_turn_ids"
        case importance
    }
}

private struct QuestionGenerationInput: Encodable {
    let batchSize: Int
    let knowledgePointID: String
    let knowledgePointTitle: String
    let dimension: String
    let mastery: Double
    let lifecycle: String
    let requestedType: String
    let sanitizedEvidence: String
    let previousCorrection: String
    let explanationZH: String
    let practiceMode: String
    let reinforcementRound: Int
    let recentBatchFeedback: [String]
    let recentScenarios: [QuestionScenarioInput]
    let recentPrompts: [String]

    enum CodingKeys: String, CodingKey {
        case batchSize = "batch_size"
        case knowledgePointID = "knowledge_point_id"
        case knowledgePointTitle = "knowledge_point_title"
        case dimension
        case mastery
        case lifecycle
        case requestedType = "requested_type"
        case sanitizedEvidence = "sanitized_evidence"
        case previousCorrection = "previous_correction"
        case explanationZH = "explanation_zh"
        case practiceMode = "practice_mode"
        case reinforcementRound = "reinforcement_round"
        case recentBatchFeedback = "recent_batch_feedback"
        case recentScenarios = "recent_scenarios"
        case recentPrompts = "recent_prompts"
    }
}

private struct QuestionScenarioInput: Encodable {
    let turnID: String
    let mode: String
    let userText: String
    let assistantText: String?

    enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case mode
        case userText = "user_text"
        case assistantText = "assistant_text"
    }
}

private struct SceneQuestionGenerationInput: Encodable {
    let batchSize: Int
    let sceneID: String
    let sceneTitle: String
    let communicationIntent: String
    let targetPattern: String
    let meaningZH: String
    let example: String
    let collocations: [String]
    let practiceMode: String
    let reinforcementRound: Int
    let recentBatchFeedback: [String]
    let recentPrompts: [String]

    enum CodingKeys: String, CodingKey {
        case batchSize = "batch_size"
        case sceneID = "scene_id"
        case sceneTitle = "scene_title"
        case communicationIntent = "communication_intent"
        case targetPattern = "target_pattern"
        case meaningZH = "meaning_zh"
        case example
        case collocations
        case practiceMode = "practice_mode"
        case reinforcementRound = "reinforcement_round"
        case recentBatchFeedback = "recent_batch_feedback"
        case recentPrompts = "recent_prompts"
    }
}

private struct AnswerGradingInput: Encodable {
    let questionID: String
    let knowledgePointID: String
    let questionType: String
    let prompt: String
    let context: String
    let rubric: String
    let referenceAnswer: String
    let learnerAnswer: String
    let hintUsed: Bool

    enum CodingKeys: String, CodingKey {
        case questionID = "question_id"
        case knowledgePointID = "knowledge_point_id"
        case questionType = "question_type"
        case prompt
        case context
        case rubric
        case referenceAnswer = "reference_answer"
        case learnerAnswer = "learner_answer"
        case hintUsed = "hint_used"
    }
}

private struct AnswerGradingBatchInput: Encodable {
    let answers: [AnswerGradingInput]
}

private struct SceneAnswerGradingBatchInput: Encodable {
    let sceneTitle: String
    let communicationIntent: String
    let targetPattern: String
    let meaningZH: String
    let collocations: [String]
    let answers: [AnswerGradingInput]

    enum CodingKeys: String, CodingKey {
        case sceneTitle = "scene_title"
        case communicationIntent = "communication_intent"
        case targetPattern = "target_pattern"
        case meaningZH = "meaning_zh"
        case collocations
        case answers
    }
}

private struct GeneratedLearningGradeWireBatch: Decodable, Sendable {
    let grades: [GeneratedLearningGradeWireItem]
}

private struct GeneratedLearningGradeWireItem: Decodable, Sendable {
    let questionID: String
    let grade: GeneratedLearningGrade

    enum CodingKeys: String, CodingKey {
        case questionID = "question_id"
        case grade
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
