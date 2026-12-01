import Foundation
import MacTranslatorCore

private let practiceProfile = OpenAIModelProfile(
    model: "self-test-model",
    reasoningEffort: .medium
)

private enum StubGrade {
    case correct
    case incorrect
    case abstained

    var json: String {
        let verdict: String
        let confidence: Double
        let demonstrated: Bool
        switch self {
        case .correct: (verdict, confidence, demonstrated) = ("correct", 0.9, true)
        case .incorrect: (verdict, confidence, demonstrated) = ("incorrect", 0.9, false)
        // Below the engine's 0.35 confidence floor, so it becomes `ungradable`.
        case .abstained: (verdict, confidence, demonstrated) = ("correct", 0.1, true)
        }
        return """
        {"verdict":"\(verdict)","confidence":\(confidence),"target_demonstrated":\(demonstrated),\
        "corrected_answer":"reference","alternative_answers":[],"explanation_zh":"说明",\
        "issues":[],"patterns":[],"key_explanations_zh":[],"follow_up":"variation"}
        """
    }
}

private func questionBatchJSON(_ label: String) -> String {
    let questions = (1...LearningEngine.expressionBatchSize).map {
        """
        {"type":"chinese_to_english","prompt":"\(label) 第 \($0) 题","context":"","hint":"",\
        "rubric":"表达完整即可","reference_answer":"reference"}
        """
    }
    return #"{"questions":["# + questions.joined(separator: ",") + "]}"
}

private func gradeBatchJSON(_ grades: [StubGrade]) -> String {
    let items = grades.enumerated().map {
        #"{"question_id":"q\#($0.offset + 1)","grade":\#($0.element.json)}"#
    }
    return #"{"grades":["# + items.joined(separator: ",") + "]}"
}

private func uniform(_ grade: StubGrade) -> [StubGrade] {
    Array(repeating: grade, count: LearningEngine.expressionBatchSize)
}

private func answers(for attempts: [LearningAttemptSnapshot]) -> [UUID: String] {
    Dictionary(
        uniqueKeysWithValues: attempts
            .filter { !$0.skipped && $0.grade == nil }
            .map { ($0.question.id, "my answer") }
    )
}

/// The outcome recorded for one session. `latestCompletedSession` cannot tell
/// apart sessions that complete within the same second, which only a test does.
private func completedOutcome(
    of sessionID: UUID?,
    in store: LearningStore
) throws -> LearningSessionCompletedPayload.Outcome? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try store.loadEvents()
        .last {
            ($0.type == .learningSessionCompleted || $0.type == .sceneSessionCompleted)
                && $0.sessionID == sessionID && sessionID != nil
        }
        .map {
            try decoder.decode(
                LearningSessionCompletedPayload.self,
                from: Data($0.payloadJSON.utf8)
            ).outcome
        }
}

/// Everything a rebuild produces, without the display order of items that
/// tie on priority (that order follows row insertion and is not part of the
/// projection).
private struct ProjectionFingerprint: Equatable {
    let knowledgePoints: [KnowledgePointSnapshot]
    let scenePatterns: [ScenePatternSnapshot]
    let sessions: [LearningSessionSnapshot?]
    let sceneSessions: [SceneSessionSnapshot?]
    let dailyPractice: LearningDailyPractice

    init(_ dashboard: LearningDashboard) {
        knowledgePoints = dashboard.knowledgePoints.sorted { $0.id < $1.id }
        scenePatterns = dashboard.sceneFluency.patterns.sorted { $0.id < $1.id }
        sessions = [dashboard.activeSession, dashboard.latestCompletedSession]
        sceneSessions = [
            dashboard.sceneFluency.activeSession,
            dashboard.sceneFluency.latestCompletedSession
        ]
        dailyPractice = dashboard.dailyPractice
    }
}

private func makeStore(_ directory: URL, logger: DiagnosticLogger) -> LearningStore {
    LearningStore(directoryURL: directory, diagnosticLogger: logger)
}

private func errorEvidence(
    _ knowledgePointID: String,
    title: String,
    count: Int,
    at date: Date
) throws -> [PendingLearningEvent] {
    try (0..<count).map { index in
        let turnID = UUID()
        return try PendingLearningEvent(
            type: .errorEvidenceObserved,
            occurredAt: date,
            knowledgePointID: knowledgePointID,
            sourceTurnID: turnID,
            idempotencyKey: "bounded-evidence:\(knowledgePointID):\(index)",
            producer: "self_test",
            payload: EvidenceObservedPayload(
                evidenceID: UUID(),
                sourceTurnID: turnID,
                sourceMode: .correct,
                sourceOrigin: .native,
                inputLanguage: .english,
                isProficiencyEvidence: true,
                knowledgePointID: knowledgePointID,
                title: title,
                dimension: .grammar,
                severity: .high,
                confidence: 0.9,
                communicationImpact: 0.8,
                sourceExcerpt: "source",
                correctedForm: "corrected",
                explanationZH: "说明"
            )
        )
    }
}

private func weaknessReview(
    _ knowledgePointID: String,
    successfulCount: Int,
    at date: Date,
    key: String
) throws -> PendingLearningEvent {
    let sessionID = UUID()
    return try PendingLearningEvent(
        type: .batchReviewCompleted,
        occurredAt: date,
        sessionID: sessionID,
        knowledgePointID: knowledgePointID,
        idempotencyKey: key,
        producer: "self_test",
        payload: BatchReviewCompletedPayload(
            sessionID: sessionID,
            batchID: UUID(),
            knowledgePointID: knowledgePointID,
            successfulCount: successfulCount,
            questionCount: 5,
            reinforcementRound: 1,
            outcome: successfulCount >= LearningEngine.passingBatchScore ? .passed : .reinforce,
            completedAt: date
        )
    )
}

private func scenePattern(
    _ patternID: String,
    sceneID: String,
    at date: Date
) throws -> PendingLearningEvent {
    try PendingLearningEvent(
        type: .scenePatternObserved,
        occurredAt: date,
        idempotencyKey: "bounded-pattern:\(patternID)",
        producer: "self_test",
        payload: ScenePatternObservedPayload(
            patternID: patternID,
            sceneID: sceneID,
            sceneTitle: "Explaining risks",
            intent: "Raise a concern.",
            pattern: "What I'm concerned about is ...",
            meaningZH: "我担心的是……",
            example: "What I'm concerned about is the rollout.",
            collocations: [],
            sourceTurnIDs: [],
            importance: 0.9
        )
    )
}

/// A scene batch exactly as builds before `LearningBatchDecision` stored it:
/// five questions, their verdicts, and a review with only the legacy outcome.
private func legacySceneBatch(
    patternID: String,
    sceneID: String,
    verdicts: [LearningVerdict?],
    successfulCount: Int = 0,
    at date: Date,
    key: String
) throws -> (sessionID: UUID, events: [PendingLearningEvent]) {
    let sessionID = UUID()
    let batchID = UUID()
    var events = [
        try PendingLearningEvent(
            type: .sceneSessionStarted,
            occurredAt: date,
            sessionID: sessionID,
            idempotencyKey: "\(key):started",
            producer: "self_test",
            payload: SceneSessionStartedPayload(
                sessionID: sessionID,
                sceneID: sceneID,
                sceneTitle: "Explaining risks",
                patternID: patternID,
                pattern: "What I'm concerned about is ...",
                planKind: .newMaterial,
                startedAt: date
            )
        )
    ]
    for (index, verdict) in verdicts.enumerated() {
        let questionID = UUID()
        let answerID = UUID()
        events.append(
            try PendingLearningEvent(
                type: .sceneQuestionPresented,
                occurredAt: date,
                sessionID: sessionID,
                idempotencyKey: "\(key):question:\(index)",
                producer: "self_test",
                payload: QuestionPresentedPayload(
                    id: questionID,
                    sessionID: sessionID,
                    ordinal: index + 1,
                    knowledgePointID: patternID,
                    generated: GeneratedLearningQuestion(
                        type: .chineseToEnglish,
                        prompt: "题目 \(index)",
                        context: "",
                        hint: "",
                        rubric: "rubric",
                        referenceAnswer: "reference"
                    ),
                    batchID: batchID,
                    batchIndex: index
                )
            )
        )
        events.append(
            try PendingLearningEvent(
                type: .sceneAnswerSubmitted,
                occurredAt: date,
                sessionID: sessionID,
                idempotencyKey: "\(key):answer:\(index)",
                producer: "self_test",
                payload: AnswerSubmittedPayload(
                    answerID: answerID,
                    sessionID: sessionID,
                    questionID: questionID,
                    answer: "answer",
                    submittedAt: date
                )
            )
        )
        guard let verdict else { continue }
        events.append(
            try PendingLearningEvent(
                type: .sceneAnswerGraded,
                occurredAt: date,
                sessionID: sessionID,
                idempotencyKey: "\(key):grade:\(index)",
                producer: "self_test",
                payload: AnswerGradedPayload(
                    gradeID: UUID(),
                    sessionID: sessionID,
                    questionID: questionID,
                    answerID: answerID,
                    knowledgePointID: patternID,
                    questionType: .chineseToEnglish,
                    usedHint: false,
                    isRetry: false,
                    verdict: verdict,
                    confidence: verdict == .ungradable ? 0.2 : 0.9,
                    targetDemonstrated: verdict == .correct,
                    correctedAnswer: "",
                    explanationZH: "",
                    issues: [],
                    followUp: .variation,
                    gradedAt: date,
                    countsTowardMastery: false
                )
            )
        )
    }
    events.append(
        try PendingLearningEvent(
            type: .sceneBatchReviewCompleted,
            occurredAt: date,
            sessionID: sessionID,
            idempotencyKey: "\(key):review",
            producer: "self_test",
            payload: SceneBatchReviewCompletedPayload(
                sessionID: sessionID,
                batchID: batchID,
                sceneID: sceneID,
                patternID: patternID,
                successfulCount: successfulCount,
                questionCount: verdicts.count,
                reinforcementRound: 1,
                outcome: .reinforce,
                completedAt: date
            )
        )
    )
    return (sessionID, events)
}

func runBoundedPracticeSelfTests(
    client: OpenAIClient,
    logger: DiagnosticLogger,
    apiKey: String,
    expect: (Bool, String) -> Void
) async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "MacTranslatorBoundedPractice-\(UUID().uuidString)",
        isDirectory: true
    )
    defer { try? FileManager.default.removeItem(at: root) }

    // MARK: The decision rule

    expect(
        LearningPracticePolicy.batchDecision(
            successfulCount: 4, abstainedCount: 0, gradedBatchesToday: 1
        ) == .passed
            && LearningPracticePolicy.batchDecision(
                successfulCount: 4, abstainedCount: 1, gradedBatchesToday: 2
            ) == .passed,
        "一批达到 4/5 即通过，与当天第几批无关"
    )
    expect(
        LearningPracticePolicy.batchDecision(
            successfulCount: 3, abstainedCount: 0, gradedBatchesToday: 1
        ) == .retryToday
            && LearningPracticePolicy.batchDecision(
                successfulCount: 3, abstainedCount: 0, gradedBatchesToday: 2
            ) == .deferred
            && LearningPracticePolicy.batchDecision(
                successfulCount: 2, abstainedCount: 0, gradedBatchesToday: 20
            ) == .deferred,
        "低于 4/5 当天只能再练一批，第二批仍未通过就延后"
    )
    expect(
        LearningPracticePolicy.batchDecision(
            successfulCount: 0, abstainedCount: 5, gradedBatchesToday: 1
        ) == .insufficientEvidence
            && LearningPracticePolicy.batchDecision(
                successfulCount: 3, abstainedCount: 1, gradedBatchesToday: 2
            ) == .insufficientEvidenceDeferred
            && LearningPracticePolicy.batchDecision(
                successfulCount: 2, abstainedCount: 1, gradedBatchesToday: 1
            ) == .retryToday,
        "弃判足以改变结果时判为证据不足，否则仍按未通过处理"
    )
    expect(
        LearningBatchDecision.insufficientEvidence.legacyOutcome == .reinforce
            && LearningBatchDecision.deferred.legacyOutcome == .reinforce
            && LearningBatchDecision.passed.legacyOutcome == .passed,
        "新决定写入旧 outcome 字段时只使用旧版本认识的取值"
    )

    // MARK: Stored events from older builds

    do {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacy = try decoder.decode(
            BatchReviewCompletedPayload.self,
            from: Data(
                """
                {"batchID":"\(UUID().uuidString)","completedAt":"2026-08-16T03:00:00Z",\
                "knowledgePointID":"grammar.tense_aspect","outcome":"paused",\
                "questionCount":5,"reinforcementRound":3,\
                "sessionID":"\(UUID().uuidString)","successfulCount":1}
                """.utf8
            )
        )
        expect(
            legacy.outcome == .paused && legacy.decision == nil
                && legacy.abstainedCount == nil,
            "不带新字段的旧批次事件（含 paused）仍能解码"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let reencoded = String(decoding: try encoder.encode(legacy), as: UTF8.self)
        expect(
            !reencoded.contains("decision") && !reencoded.contains("abstainedCount"),
            "没有决定的批次事件不会写出新字段"
        )
    } catch {
        expect(false, "旧批次事件解码自检出错：\(error.localizedDescription)")
    }

    // MARK: Projector upgrade of historical batches

    do {
        let store = makeStore(
            root.appendingPathComponent("historical", isDirectory: true),
            logger: logger
        )
        let observedAt = Date(timeIntervalSince1970: 1_755_000_000)
        let reviewedAt = observedAt.addingTimeInterval(40 * 86_400)
        let sceneID = "scene.history"
        let abstainedID = "pattern.history.abstained"
        let failedID = "pattern.history.failed"
        let incompleteID = "pattern.history.incomplete"
        let mixedID = "pattern.history.mixed"
        try store.append(
            try [abstainedID, failedID, incompleteID, mixedID].map {
                try scenePattern($0, sceneID: sceneID, at: observedAt)
            }
        )
        let abstained = try legacySceneBatch(
            patternID: abstainedID,
            sceneID: sceneID,
            verdicts: Array(repeating: .ungradable, count: 5),
            at: reviewedAt,
            key: "history-abstained"
        )
        let failed = try legacySceneBatch(
            patternID: failedID,
            sceneID: sceneID,
            verdicts: Array(repeating: .incorrect, count: 5),
            at: reviewedAt,
            key: "history-failed"
        )
        let incomplete = try legacySceneBatch(
            patternID: incompleteID,
            sceneID: sceneID,
            verdicts: [.ungradable, .ungradable, .ungradable, .ungradable, nil],
            at: reviewedAt,
            key: "history-incomplete"
        )
        let mixed = try legacySceneBatch(
            patternID: mixedID,
            sceneID: sceneID,
            verdicts: [.ungradable, .ungradable, .ungradable, .ungradable, .incorrect],
            at: reviewedAt,
            key: "history-mixed"
        )
        try store.append(abstained.events + failed.events + incomplete.events + mixed.events)

        let dashboard = try store.dashboard()
        func pattern(_ id: String) -> ScenePatternSnapshot? {
            dashboard.sceneFluency.patterns.first { $0.id == id }
        }
        let neutral = pattern(abstainedID)
        expect(
            neutral?.mastery == 0.35 && neutral?.lapseCount == 0
                && neutral?.reviewStage == 0 && neutral?.lastReviewedAt == nil
                && neutral?.lastReviewPassed == false && neutral?.lifecycle == .learning
                && neutral?.dueAt == observedAt && neutral?.hasBeenPractised == false,
            "历史上整批弃判的 Scene 批次在重放时保持批次之前的掌握度和复习计划"
        )
        let storedReview = try store.loadEvents().first {
            $0.type == .sceneBatchReviewCompleted && $0.sessionID == abstained.sessionID
        }
        expect(
            storedReview?.payloadJSON.contains(#""outcome":"reinforce""#) == true
                && storedReview?.payloadJSON.contains(#""successfulCount":0"#) == true
                && storedReview?.payloadJSON.contains("decision") == false,
            "事件日志里已存的 0/5 和 reinforce 不会被改写"
        )
        for (id, label) in [
            (failedID, "真正的 0/5"),
            (incompleteID, "判定不完整的批次"),
            (mixedID, "只有部分弃判的批次")
        ] {
            let snapshot = pattern(id)
            expect(
                snapshot?.lapseCount == 1 && (snapshot?.mastery ?? 1) < 0.35
                    && snapshot?.lastReviewedAt != nil,
                "\(label)在重放时保持原有的失败处理"
            )
        }

        try store.rebuildProjections()
        let firstRebuild = try store.dashboard()
        try store.rebuildProjections()
        let secondRebuild = try store.dashboard()
        expect(
            ProjectionFingerprint(firstRebuild) == ProjectionFingerprint(dashboard)
                && ProjectionFingerprint(secondRebuild) == ProjectionFingerprint(firstRebuild),
            "连续两次重建投影得到相同结果"
        )

        // The same rule on the Weakness track, which shares the reducer path.
        let knowledgePointID = "grammar.modals"
        let sessionID = UUID()
        let batchID = UUID()
        var weaknessEvents = try errorEvidence(
            knowledgePointID,
            title: "Modal verbs",
            count: 1,
            at: observedAt
        )
        weaknessEvents.append(
            try PendingLearningEvent(
                type: .learningSessionStarted,
                occurredAt: reviewedAt,
                sessionID: sessionID,
                idempotencyKey: "history-weakness:started",
                producer: "self_test",
                payload: LearningSessionStartedPayload(
                    sessionID: sessionID,
                    startedAt: reviewedAt
                )
            )
        )
        weaknessEvents.append(
            try PendingLearningEvent(
                type: .sessionFocusSelected,
                occurredAt: reviewedAt,
                sessionID: sessionID,
                knowledgePointID: knowledgePointID,
                idempotencyKey: "history-weakness:focus",
                producer: "self_test",
                payload: SessionFocusSelectedPayload(
                    sessionID: sessionID,
                    knowledgePointID: knowledgePointID,
                    title: "Modal verbs",
                    reason: "self-test",
                    planKind: .newMaterial
                )
            )
        )
        try store.append(weaknessEvents)
        let before = try store.dashboard().knowledgePoints.first {
            $0.id == knowledgePointID
        }
        var batchEvents: [PendingLearningEvent] = []
        for index in 0..<5 {
            let questionID = UUID()
            let answerID = UUID()
            batchEvents.append(
                try PendingLearningEvent(
                    type: .questionPresented,
                    occurredAt: reviewedAt,
                    sessionID: sessionID,
                    idempotencyKey: "history-weakness:question:\(index)",
                    producer: "self_test",
                    payload: QuestionPresentedPayload(
                        id: questionID,
                        sessionID: sessionID,
                        ordinal: index + 1,
                        knowledgePointID: knowledgePointID,
                        generated: GeneratedLearningQuestion(
                            type: .chineseToEnglish,
                            prompt: "题目 \(index)",
                            context: "",
                            hint: "",
                            rubric: "rubric",
                            referenceAnswer: "reference"
                        ),
                        batchID: batchID,
                        batchIndex: index
                    )
                )
            )
            batchEvents.append(
                try PendingLearningEvent(
                    type: .answerSubmitted,
                    occurredAt: reviewedAt,
                    sessionID: sessionID,
                    idempotencyKey: "history-weakness:answer:\(index)",
                    producer: "self_test",
                    payload: AnswerSubmittedPayload(
                        answerID: answerID,
                        sessionID: sessionID,
                        questionID: questionID,
                        answer: "answer",
                        submittedAt: reviewedAt
                    )
                )
            )
            batchEvents.append(
                try PendingLearningEvent(
                    type: .answerGraded,
                    occurredAt: reviewedAt,
                    sessionID: sessionID,
                    idempotencyKey: "history-weakness:grade:\(index)",
                    producer: "self_test",
                    payload: AnswerGradedPayload(
                        gradeID: UUID(),
                        sessionID: sessionID,
                        questionID: questionID,
                        answerID: answerID,
                        knowledgePointID: knowledgePointID,
                        questionType: .chineseToEnglish,
                        usedHint: false,
                        isRetry: false,
                        verdict: .ungradable,
                        confidence: 0.2,
                        targetDemonstrated: false,
                        correctedAnswer: "",
                        explanationZH: "",
                        issues: [],
                        followUp: .variation,
                        gradedAt: reviewedAt,
                        countsTowardMastery: false
                    )
                )
            )
        }
        batchEvents.append(
            try PendingLearningEvent(
                type: .batchReviewCompleted,
                occurredAt: reviewedAt,
                sessionID: sessionID,
                knowledgePointID: knowledgePointID,
                idempotencyKey: "history-weakness:review",
                producer: "self_test",
                payload: BatchReviewCompletedPayload(
                    sessionID: sessionID,
                    batchID: batchID,
                    knowledgePointID: knowledgePointID,
                    successfulCount: 0,
                    questionCount: 5,
                    reinforcementRound: 1,
                    outcome: .reinforce,
                    completedAt: reviewedAt
                )
            )
        )
        try store.append(batchEvents)
        let weaknessDashboard = try store.dashboard()
        let after = weaknessDashboard.knowledgePoints.first { $0.id == knowledgePointID }
        expect(
            before != nil && after == before,
            "历史上整批弃判的 Weakness 批次同样不改变知识点投影"
        )
        expect(
            weaknessDashboard.activeSession?.batchReviews.map(\.decision)
                == [.insufficientEvidence]
                && weaknessDashboard.activeSession?.batchReviews.first?.abstainedCount == 5,
            "重新打开时 session 带有同一个证据不足的决定"
        )
        // Reopened on a later day: the banner and Continue read that decision
        // and offer another batch.
        let reopened = weaknessDashboard.activeSession
        let reopenedDecision = reopened.flatMap {
            LearningPracticePolicy.decision(
                for: $0.attempts,
                reviews: $0.batchReviews
            )
        }
        expect(
            reopenedDecision == .insufficientEvidence
                && LearningPracticePolicy.canRetry(
                    decision: .insufficientEvidence,
                    focusKey: LearningDailyPractice.weaknessKey(knowledgePointID),
                    dailyPractice: weaknessDashboard.dailyPractice
                ),
            "之后重新打开证据不足的批次时可以再来一批"
        )
    } catch {
        expect(false, "历史批次重放自检出错：\(error.localizedDescription)")
    }

    // MARK: Scoring with abstentions on new events

    do {
        let store = makeStore(
            root.appendingPathComponent("abstention-scoring", isDirectory: true),
            logger: logger
        )
        let observedAt = Date(timeIntervalSince1970: 1_755_000_000)
        let reviewedAt = observedAt.addingTimeInterval(86_400)
        func failure(
            _ knowledgePointID: String,
            abstainedCount: Int?,
            decision: LearningBatchDecision?
        ) throws -> PendingLearningEvent {
            let sessionID = UUID()
            return try PendingLearningEvent(
                type: .batchReviewCompleted,
                occurredAt: reviewedAt,
                sessionID: sessionID,
                knowledgePointID: knowledgePointID,
                idempotencyKey: "abstention-scoring:\(knowledgePointID)",
                producer: "self_test",
                payload: BatchReviewCompletedPayload(
                    sessionID: sessionID,
                    batchID: UUID(),
                    knowledgePointID: knowledgePointID,
                    successfulCount: 2,
                    questionCount: 5,
                    reinforcementRound: 1,
                    outcome: .reinforce,
                    completedAt: reviewedAt,
                    abstainedCount: abstainedCount,
                    decision: decision
                )
            )
        }
        try store.append(
            try errorEvidence("grammar.negation", title: "Negation", count: 1, at: observedAt)
                + errorEvidence("grammar.word_order", title: "Word order", count: 1, at: observedAt)
        )
        try store.append([
            try failure("grammar.negation", abstainedCount: nil, decision: nil),
            try failure("grammar.word_order", abstainedCount: 1, decision: .retryToday)
        ])
        let points = try store.dashboard().knowledgePoints
        let withoutAbstention = points.first { $0.id == "grammar.negation" }
        let withAbstention = points.first { $0.id == "grammar.word_order" }
        expect(
            withoutAbstention?.lapseCount == 1 && withAbstention?.lapseCount == 1
                && (withAbstention?.mastery ?? 0) > (withoutAbstention?.mastery ?? 1),
            "未通过的批次里弃判的题不计入得分分母，其余仍按失败处理"
        )
    } catch {
        expect(false, "弃判计分自检出错：\(error.localizedDescription)")
    }

    // MARK: Today's plan across sessions and tracks

    do {
        let calendar = Calendar.current
        let now = Date()
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        func review(
            _ decision: LearningBatchDecision,
            at date: Date
        ) -> LearningBatchReviewSnapshot {
            LearningBatchReviewSnapshot(
                batchID: UUID(),
                successfulCount: decision == .passed ? 4 : 1,
                questionCount: 5,
                abstainedCount: 0,
                decision: decision,
                completedAt: date
            )
        }
        func openQuestion(_ sessionID: UUID) -> LearningAttemptSnapshot {
            let id = UUID()
            return LearningAttemptSnapshot(
                id: id,
                question: QuestionPresentedPayload(
                    id: id,
                    sessionID: sessionID,
                    ordinal: 1,
                    knowledgePointID: "grammar.modals",
                    generated: GeneratedLearningQuestion(
                        type: .chineseToEnglish,
                        prompt: "题目",
                        context: "",
                        hint: "",
                        rubric: "rubric",
                        referenceAnswer: "reference"
                    ),
                    batchID: UUID(),
                    batchIndex: 0
                )
            )
        }
        let carriedID = UUID()
        let plan = LearningDailyPractice.make(
            weaknessSessions: [
                // Two sessions on one focus today: one failure each.
                LearningSessionSnapshot(
                    id: UUID(), status: .completed, startedAt: now, updatedAt: now,
                    focusKnowledgePointID: "grammar.tense_aspect",
                    batchReviews: [review(.retryToday, at: now)]
                ),
                LearningSessionSnapshot(
                    id: UUID(), status: .completed, startedAt: now, updatedAt: now,
                    focusKnowledgePointID: "grammar.tense_aspect",
                    batchReviews: [review(.deferred, at: now)]
                ),
                // Failed twice yesterday and closed today: not part of today.
                LearningSessionSnapshot(
                    id: UUID(), status: .completed, startedAt: yesterday, updatedAt: now,
                    focusKnowledgePointID: "grammar.prepositions",
                    batchReviews: [
                        review(.retryToday, at: yesterday),
                        review(.deferred, at: yesterday)
                    ],
                    lastQuestionPresentedAt: yesterday
                ),
                // Left unanswered yesterday and still open.
                LearningSessionSnapshot(
                    id: carriedID, status: .active, startedAt: yesterday, updatedAt: yesterday,
                    focusKnowledgePointID: "grammar.modals",
                    attempts: [openQuestion(carriedID)],
                    lastQuestionPresentedAt: yesterday
                )
            ],
            sceneSessions: [
                SceneSessionSnapshot(
                    id: UUID(), status: .completed, startedAt: now, updatedAt: now,
                    sceneID: "scene.a", sceneTitle: "A", patternID: "pattern.a",
                    pattern: "A", planKind: .newMaterial,
                    batchReviews: [review(.passed, at: now)]
                )
            ],
            now: now
        )
        let tense = LearningDailyPractice.weaknessKey("grammar.tense_aspect")
        let prepositions = LearningDailyPractice.weaknessKey("grammar.prepositions")
        let modals = LearningDailyPractice.weaknessKey("grammar.modals")
        let patternA = LearningDailyPractice.sceneKey("pattern.a")
        expect(
            plan.gradedBatchCount(tense) == 2 && plan.isDoneToday(tense)
                && !plan.canPractise(tense),
            "同一知识点的批次按本地日期跨 session 计数，两批后当天不再安排"
        )
        expect(
            plan.plannedFocusKeys == [tense, modals, patternA]
                && plan.remainingFocusSlots == 0,
            "每天最多三个 focus，两个 track 合计，跨天未答完的 focus 只算一次"
        )
        expect(
            plan.isDoneToday(patternA) && !plan.canPractise(patternA)
                && plan.canPractise(modals) && !plan.canPractise(prepositions),
            "名额用完后只能继续今天已经开始且未完成的 focus"
        )
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        let nextDay = LearningDailyPractice.make(
            weaknessSessions: [
                LearningSessionSnapshot(
                    id: UUID(), status: .completed, startedAt: now, updatedAt: now,
                    focusKnowledgePointID: "grammar.tense_aspect",
                    batchReviews: [review(.retryToday, at: now), review(.deferred, at: now)]
                )
            ],
            sceneSessions: [],
            now: tomorrow
        )
        expect(
            nextDay.canPractise(tense) && nextDay.remainingFocusSlots == 3,
            "延后的知识点在之后的日子重新可练"
        )
    }

    // MARK: Weakness track through the engine

    do {
        let directory = root.appendingPathComponent("weakness-engine", isDirectory: true)
        let store = makeStore(directory, logger: logger)
        let engine = LearningEngine(
            historyStore: ChatHistoryStore(directoryURL: directory),
            learningStore: store,
            client: client,
            diagnosticLogger: logger
        )
        let now = Date()
        let lapsedID = "grammar.tense_aspect"
        let secondID = "grammar.prepositions"
        let thirdID = "grammar.modals"
        let fourthID = "grammar.negation"
        try store.append(
            try errorEvidence(lapsedID, title: "Tense and aspect", count: 1, at: now.addingTimeInterval(-20 * 86_400))
                + errorEvidence(secondID, title: "Prepositions", count: 3, at: now.addingTimeInterval(-20 * 86_400))
                + errorEvidence(thirdID, title: "Modal verbs", count: 2, at: now.addingTimeInterval(-20 * 86_400))
                + errorEvidence(fourthID, title: "Negation", count: 1, at: now.addingTimeInterval(-20 * 86_400))
        )
        try store.append([
            try weaknessReview(lapsedID, successfulCount: 5, at: now.addingTimeInterval(-10 * 86_400), key: "seed-pass"),
            try weaknessReview(lapsedID, successfulCount: 1, at: now.addingTimeInterval(-5 * 86_400), key: "seed-lapse")
        ])
        let seeded = try store.dashboard()
        expect(
            seeded.knowledgePoints.first { $0.id == lapsedID }?.lifecycle == .lapsed
                && seeded.dailyPractice == .empty,
            "自测准备：一个遗忘的知识点，今天还没有练习"
        )

        OpenAIStubURLProtocol.configure([
            .structuredSuccess(questionBatchJSON("lapsed-1")),
            .structuredSuccess(gradeBatchJSON(uniform(.incorrect))),
            .structuredSuccess(questionBatchJSON("lapsed-2")),
            .structuredSuccess(gradeBatchJSON(uniform(.incorrect))),
            .structuredSuccess(questionBatchJSON("second-1")),
            .structuredSuccess(gradeBatchJSON(uniform(.correct))),
            .structuredSuccess(questionBatchJSON("third-1")),
            .structuredSuccess(gradeBatchJSON(uniform(.abstained))),
            .structuredSuccess(questionBatchJSON("third-2")),
            .structuredSuccess(gradeBatchJSON(uniform(.abstained)))
        ])

        var dashboard = try await engine.startOrResumeSession(
            apiKey: apiKey,
            profile: practiceProfile
        )
        let firstSessionID = dashboard.activeSession?.id
        expect(
            dashboard.activeSession?.focusKnowledgePointID == lapsedID
                && LearningPracticePolicy.hasOpenQuestions(in: dashboard, scene: false)
                && !LearningPracticePolicy.hasOpenQuestions(in: dashboard, scene: true),
            "到期的遗忘知识点先被安排，且只有出了题的 track 才算题目就绪"
        )
        dashboard = try await engine.submitAnswers(
            answers(for: dashboard.activeSession?.attempts ?? []),
            apiKey: apiKey,
            profile: practiceProfile
        )
        expect(
            dashboard.activeSession?.batchReviews.map(\.decision) == [.retryToday]
                && dashboard.dailyPractice.gradedBatchCount(
                    LearningDailyPractice.weaknessKey(lapsedID)
                ) == 1,
            "第一批未通过记录为当天可再练一批"
        )
        dashboard = try await engine.continueSession(apiKey: apiKey, profile: practiceProfile)
        expect(
            dashboard.activeSession?.id == firstSessionID
                && dashboard.activeSession?.attempts.count == 10,
            "Continue 在同一知识点上只再出一批"
        )
        dashboard = try await engine.submitAnswers(
            answers(for: dashboard.activeSession?.attempts ?? []),
            apiKey: apiKey,
            profile: practiceProfile
        )
        let lapsedAfterTwoFailures = dashboard.knowledgePoints.first { $0.id == lapsedID }
        expect(
            dashboard.activeSession?.batchReviews.map(\.decision) == [.retryToday, .deferred]
                && lapsedAfterTwoFailures?.lifecycle == .lapsed
                && dashboard.dailyPractice.isDoneToday(
                    LearningDailyPractice.weaknessKey(lapsedID)
                ),
            "第二批仍未通过记录为延后"
        )
        expect(
            !LearningPracticePolicy.weaknessCandidates(in: dashboard).due.contains {
                $0.id == lapsedID
            },
            "延后的知识点即使处于遗忘状态也不会在当天再被选中"
        )

        dashboard = try await engine.continueSession(apiKey: apiKey, profile: practiceProfile)
        expect(
            try completedOutcome(of: firstSessionID, in: store) == .needsReview
                && dashboard.activeSession?.focusKnowledgePointID == secondID,
            "延后之后 Continue 结束该知识点并换到下一个符合条件的 focus"
        )
        dashboard = try await engine.submitAnswers(
            answers(for: dashboard.activeSession?.attempts ?? []),
            apiKey: apiKey,
            profile: practiceProfile
        )
        expect(
            dashboard.activeSession?.batchReviews.map(\.decision) == [.passed],
            "达到 4/5 记录为通过"
        )
        let secondSessionID = dashboard.activeSession?.id
        dashboard = try await engine.continueSession(apiKey: apiKey, profile: practiceProfile)
        expect(
            try completedOutcome(of: secondSessionID, in: store) == .goodForToday
                && dashboard.activeSession?.focusKnowledgePointID == thirdID
                && dashboard.dailyPractice.remainingFocusSlots == 0,
            "通过后进入当天第三个 focus，名额用完"
        )

        let thirdBefore = dashboard.knowledgePoints.first { $0.id == thirdID }
        dashboard = try await engine.submitAnswers(
            answers(for: dashboard.activeSession?.attempts ?? []),
            apiKey: apiKey,
            profile: practiceProfile
        )
        expect(
            dashboard.activeSession?.batchReviews.map(\.decision) == [.insufficientEvidence]
                && dashboard.knowledgePoints.first { $0.id == thirdID } == thirdBefore,
            "整批弃判记录为证据不足，知识点的掌握度和复习计划不变"
        )
        let neutralReview = try store.loadEvents().last { $0.type == .batchReviewCompleted }
        expect(
            neutralReview?.payloadJSON.contains(#""decision":"insufficient_evidence""#) == true
                && neutralReview?.payloadJSON.contains(#""abstainedCount":5"#) == true
                && neutralReview?.payloadJSON.contains(#""outcome":"reinforce""#) == true,
            "证据不足的批次事件带有新字段，旧 outcome 字段保持旧取值"
        )
        dashboard = try await engine.continueSession(apiKey: apiKey, profile: practiceProfile)
        dashboard = try await engine.submitAnswers(
            answers(for: dashboard.activeSession?.attempts ?? []),
            apiKey: apiKey,
            profile: practiceProfile
        )
        expect(
            dashboard.activeSession?.batchReviews.map(\.decision)
                == [.insufficientEvidence, .insufficientEvidenceDeferred]
                && dashboard.knowledgePoints.first { $0.id == thirdID } == thirdBefore,
            "证据不足的批次仍计入当天两批的上限"
        )

        let requestsBeforeEnd = OpenAIStubURLProtocol.requestCount
        let thirdSessionID = dashboard.activeSession?.id
        dashboard = try await engine.continueSession(apiKey: apiKey, profile: practiceProfile)
        expect(
            dashboard.activeSession?.id == thirdSessionID
                && dashboard.activeSession?.attempts.count == 10
                && !LearningPracticePolicy.hasScheduledWeaknessFocus(in: dashboard)
                && !LearningPracticePolicy.hasOpenQuestions(in: dashboard, scene: false),
            "当天名额用完后 Continue 保留反馈，不再出题"
        )
        dashboard = try await engine.endSession()
        expect(
            try dashboard.activeSession == nil
                && completedOutcome(of: thirdSessionID, in: store) == .needsReview,
            "Finish 按同一个决定结束 session"
        )
        dashboard = try await engine.startOrResumeSession(
            apiKey: apiKey,
            profile: practiceProfile,
            allowEarlyReview: true
        )
        expect(
            dashboard.activeSession == nil
                && dashboard.knowledgePoints.contains { $0.id == fourthID && !$0.hasBeenPractised },
            "当天完成后再次开始不会开启第四个 focus"
        )

        try store.append(try scenePattern("pattern.budget", sceneID: "scene.budget", at: now))
        dashboard = try await engine.startOrResumeSceneSession(
            apiKey: apiKey,
            profile: practiceProfile
        )
        let explicitScene = try await engine.startOrResumeSceneSession(
            apiKey: apiKey,
            profile: practiceProfile,
            sceneID: "scene.budget"
        )
        expect(
            dashboard.sceneFluency.activeSession == nil
                && explicitScene.sceneFluency.activeSession == nil
                && OpenAIStubURLProtocol.requestCount == requestsBeforeEnd
                && requestsBeforeEnd == 10,
            "三个 focus 的名额由两个 track 共用，用完后不再发出任何出题请求"
        )

        let todayDashboard = try store.dashboard()
        try store.rebuildProjections()
        let replayed = try store.dashboard()
        try store.rebuildProjections()
        let replayedAgain = try store.dashboard()
        expect(
            ProjectionFingerprint(replayed) == ProjectionFingerprint(todayDashboard)
                && ProjectionFingerprint(replayedAgain) == ProjectionFingerprint(replayed),
            "带有新决定的事件重放两次得到相同结果"
        )

        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        let tomorrowDashboard = try store.dashboard(now: tomorrow)
        let tomorrowCandidates = LearningPracticePolicy.weaknessCandidates(
            in: tomorrowDashboard,
            now: tomorrow
        )
        expect(
            tomorrowDashboard.dailyPractice == .empty
                && tomorrowCandidates.due.contains { $0.id == lapsedID }
                && tomorrowCandidates.newMaterial.contains { $0.id == thirdID },
            "延后和证据不足的知识点第二天重新进入计划"
        )
    } catch {
        expect(false, "Weakness 每日上限自检出错：\(error.localizedDescription)")
    }

    // MARK: Practising ahead of schedule

    do {
        let directory = root.appendingPathComponent("early-review", isDirectory: true)
        let store = makeStore(directory, logger: logger)
        let engine = LearningEngine(
            historyStore: ChatHistoryStore(directoryURL: directory),
            learningStore: store,
            client: client,
            diagnosticLogger: logger
        )
        let knowledgePointID = "vocabulary.collocation"
        let now = Date()
        try store.append(
            try errorEvidence(knowledgePointID, title: "Collocation", count: 1, at: now.addingTimeInterval(-20 * 86_400))
                + [weaknessReview(knowledgePointID, successfulCount: 5, at: now.addingTimeInterval(-3_600), key: "early-pass")]
        )
        OpenAIStubURLProtocol.configure([
            .structuredSuccess(questionBatchJSON("early"))
        ])
        var dashboard = try await engine.startOrResumeSession(
            apiKey: apiKey,
            profile: practiceProfile
        )
        expect(
            dashboard.activeSession == nil && OpenAIStubURLProtocol.requestCount == 0,
            "没有到期内容时不会自动安排还没到期的知识点"
        )
        dashboard = try await engine.startOrResumeSession(
            apiKey: apiKey,
            profile: practiceProfile,
            allowEarlyReview: true
        )
        expect(
            dashboard.activeSession?.focusKnowledgePointID == knowledgePointID
                && OpenAIStubURLProtocol.requestCount == 1,
            "提前做维护性复习只在用户明确选择时发生"
        )
    } catch {
        expect(false, "提前复习自检出错：\(error.localizedDescription)")
    }

    // MARK: Scene track through the engine

    do {
        let directory = root.appendingPathComponent("scene-engine", isDirectory: true)
        let store = makeStore(directory, logger: logger)
        let engine = LearningEngine(
            historyStore: ChatHistoryStore(directoryURL: directory),
            learningStore: store,
            client: client,
            diagnosticLogger: logger
        )
        let patternID = "pattern.scene.engine"
        let sceneID = "scene.engine"
        try store.append(
            try scenePattern(patternID, sceneID: sceneID, at: Date().addingTimeInterval(-86_400))
        )
        let before = try store.dashboard().sceneFluency.patterns.first { $0.id == patternID }

        OpenAIStubURLProtocol.configure([
            .structuredSuccess(questionBatchJSON("scene-1")),
            .structuredSuccess(gradeBatchJSON(uniform(.abstained))),
            .structuredSuccess(questionBatchJSON("scene-2")),
            .structuredSuccess(gradeBatchJSON(uniform(.incorrect)))
        ])
        var dashboard = try await engine.startOrResumeSceneSession(
            apiKey: apiKey,
            profile: practiceProfile
        )
        dashboard = try await engine.submitSceneAnswers(
            answers(for: dashboard.sceneFluency.activeSession?.attempts ?? []),
            apiKey: apiKey,
            profile: practiceProfile
        )
        expect(
            dashboard.sceneFluency.activeSession?.batchReviews.map(\.decision)
                == [.insufficientEvidence]
                && dashboard.sceneFluency.patterns.first { $0.id == patternID } == before
                && before != nil,
            "Scene 整批弃判记录为证据不足，句式的掌握度和复习计划不变"
        )
        dashboard = try await engine.continueSceneSession(
            apiKey: apiKey,
            profile: practiceProfile
        )
        dashboard = try await engine.submitSceneAnswers(
            answers(for: dashboard.sceneFluency.activeSession?.attempts ?? []),
            apiKey: apiKey,
            profile: practiceProfile
        )
        let failed = dashboard.sceneFluency.patterns.first { $0.id == patternID }
        expect(
            dashboard.sceneFluency.activeSession?.batchReviews.map(\.decision)
                == [.insufficientEvidence, .deferred]
                && failed?.lapseCount == 1,
            "Scene 当天第二批未通过记录为延后，只有真正的失败计入遗忘"
        )
        let sessionID = dashboard.sceneFluency.activeSession?.id
        dashboard = try await engine.continueSceneSession(
            apiKey: apiKey,
            profile: practiceProfile
        )
        expect(
            dashboard.sceneFluency.activeSession?.id == sessionID
                && OpenAIStubURLProtocol.requestCount == 4,
            "Scene 没有其他符合条件的句式时 Continue 保留反馈"
        )
        dashboard = try await engine.endSceneSession()
        let explicit = try await engine.startOrResumeSceneSession(
            apiKey: apiKey,
            profile: practiceProfile,
            sceneID: sceneID
        )
        expect(
            try completedOutcome(of: sessionID, in: store) == .needsReview
                && explicit.sceneFluency.activeSession == nil
                && OpenAIStubURLProtocol.requestCount == 4,
            "明确选择场景也不能绕过当天两批的上限"
        )
    } catch {
        expect(false, "Scene 每日上限自检出错：\(error.localizedDescription)")
    }
}
