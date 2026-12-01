import Foundation

/// The daily practice rules shared by the engine and the Learn views, so the
/// planner, the feedback banner, Continue and Finish cannot disagree.
public enum LearningPracticePolicy {
    public struct Candidates<Focus> {
        /// Practised before and due again (or lapsed).
        public let due: [Focus]
        public let newMaterial: [Focus]
        /// Practised and not due yet. Only an explicit choice may use these.
        public let early: [Focus]

        public var hasScheduled: Bool {
            !due.isEmpty || !newMaterial.isEmpty
        }
    }

    public static func batchDecision(
        successfulCount: Int,
        abstainedCount: Int,
        gradedBatchesToday: Int
    ) -> LearningBatchDecision {
        if successfulCount >= LearningEngine.passingBatchScore {
            return .passed
        }
        let allowanceUsed = gradedBatchesToday >= LearningDailyPractice.batchLimitPerFocus
        // The abstained answers alone could have turned this batch into a pass,
        // so it proves nothing about the learner.
        if successfulCount + abstainedCount >= LearningEngine.passingBatchScore {
            return allowanceUsed ? .insufficientEvidenceDeferred : .insufficientEvidence
        }
        return allowanceUsed ? .deferred : .retryToday
    }

    public static func isSuccessful(_ attempt: LearningAttemptSnapshot) -> Bool {
        guard let grade = attempt.grade else { return false }
        return grade.targetDemonstrated
            && (grade.verdict == .correct || grade.verdict == .acceptable)
    }

    /// The recorded decision for a fully graded batch, or nil while the batch
    /// is still open.
    public static func decision(
        for batch: [LearningAttemptSnapshot],
        reviews: [LearningBatchReviewSnapshot]
    ) -> LearningBatchDecision? {
        let graded = batch.filter { !$0.skipped }
        guard !graded.isEmpty, graded.allSatisfy({ $0.grade != nil }) else {
            return nil
        }
        if let batchID = graded.first?.question.batchID,
           let review = reviews.last(where: { $0.batchID == batchID }) {
            return review.decision
        }
        return graded.filter(isSuccessful).count >= LearningEngine.passingBatchScore
            ? .passed
            : .retryToday
    }

    /// Whether Continue should give the same focus another batch now. A
    /// decision recorded on an earlier day is re-read against today's plan.
    public static func canRetry(
        decision: LearningBatchDecision,
        focusKey: String,
        dailyPractice: LearningDailyPractice
    ) -> Bool {
        decision != .passed && dailyPractice.canPractise(focusKey)
    }

    public static func sessionOutcome(
        afterFinishing decision: LearningBatchDecision?,
        focusKey: String,
        dailyPractice: LearningDailyPractice
    ) -> LearningSessionCompletedPayload.Outcome {
        guard let decision else { return .userEnded }
        if decision == .passed { return .goodForToday }
        return dailyPractice.isDoneToday(focusKey) ? .needsReview : .userEnded
    }

    public static func weaknessCandidates(
        in dashboard: LearningDashboard,
        now: Date = Date()
    ) -> Candidates<KnowledgePointSnapshot> {
        let eligible = dashboard.knowledgePoints.filter {
            $0.dimension.isTrainable
                && dashboard.dailyPractice.canPractise(
                    LearningDailyPractice.weaknessKey($0.id)
                )
        }
        let practised = eligible.filter(\.hasBeenPractised)
        func isDue(_ point: KnowledgePointSnapshot) -> Bool {
            point.lifecycle == .lapsed || (point.dueAt.map { $0 <= now } ?? false)
        }
        return Candidates(
            due: practised.filter(isDue),
            newMaterial: eligible.filter { !$0.hasBeenPractised },
            early: practised.filter { !isDue($0) }
        )
    }

    public static func sceneCandidates(
        in dashboard: LearningDashboard,
        sceneID: String? = nil,
        now: Date = Date()
    ) -> Candidates<ScenePatternSnapshot> {
        let eligible = dashboard.sceneFluency.patterns.filter {
            (sceneID == nil || $0.sceneID == sceneID)
                && dashboard.dailyPractice.canPractise(
                    LearningDailyPractice.sceneKey($0.id)
                )
        }
        let practised = eligible.filter(\.hasBeenPractised)
        func isDue(_ pattern: ScenePatternSnapshot) -> Bool {
            pattern.lifecycle == .lapsed || (pattern.dueAt.map { $0 <= now } ?? false)
        }
        return Candidates(
            due: practised.filter(isDue),
            newMaterial: eligible.filter { !$0.hasBeenPractised },
            early: practised.filter { !isDue($0) }
        )
    }

    /// Whether Start or Continue can open another Weakness focus today.
    public static func hasScheduledWeaknessFocus(
        in dashboard: LearningDashboard,
        now: Date = Date()
    ) -> Bool {
        guard dashboard.knowledgePoints.contains(where: { $0.dimension.isTrainable }) else {
            return dashboard.dailyPractice.canPractise(
                LearningDailyPractice.weaknessKey(LearningTaxonomy.fallback.id)
            )
        }
        return weaknessCandidates(in: dashboard, now: now).hasScheduled
    }

    /// Whether the dashboard holds questions the learner can answer on a track.
    public static func hasOpenQuestions(
        in dashboard: LearningDashboard,
        scene: Bool
    ) -> Bool {
        let attempts = scene
            ? dashboard.sceneFluency.activeSession?.attempts
            : dashboard.activeSession?.attempts
        return (attempts ?? []).contains { !$0.skipped && $0.grade == nil }
    }
}
