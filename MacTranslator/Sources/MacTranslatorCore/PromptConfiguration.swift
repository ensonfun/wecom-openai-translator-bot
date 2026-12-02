import Foundation

public enum PromptKind: String, CaseIterable, Identifiable, Sendable {
    case translate
    case correct
    case slack
    case historyAnalyzer
    case questionGenerator
    case answerGrader
    case sceneQuestionGenerator
    case sceneAnswerGrader

    public static let chatKinds: [Self] = [.translate, .correct, .slack]
    public static let learnKinds: [Self] = [
        .historyAnalyzer,
        .questionGenerator,
        .answerGrader,
        .sceneQuestionGenerator,
        .sceneAnswerGrader
    ]

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .translate: "Default"
        case .correct: "T / Correction"
        case .slack: "S / Slack"
        case .historyAnalyzer: "History Analysis"
        case .questionGenerator: "Expression Generation"
        case .answerGrader: "Expression Grading"
        case .sceneQuestionGenerator: "Scene Fluency Generation"
        case .sceneAnswerGrader: "Scene Fluency Grading"
        }
    }

    public var usageDescription: String {
        switch self {
        case .translate: "Used when the message has no command prefix."
        case .correct: "Used when the message starts with t followed by a space."
        case .slack: "Used when the message starts with s followed by a space."
        case .historyAnalyzer: "Extracts language evidence and scene patterns from new Chat history."
        case .questionGenerator: "Generates a batch of expression exercises for a knowledge point."
        case .answerGrader: "Grades expression answers and generates feedback."
        case .sceneQuestionGenerator: "Generates a batch of exercises for a Scene Fluency pattern."
        case .sceneAnswerGrader: "Grades Scene Fluency answers and generates feedback."
        }
    }

    public var defaultsKey: String {
        "prompt.\(rawValue)"
    }

    public var defaultPrompt: String {
        switch self {
        case .translate: TranslationPrompts.translate
        case .correct: TranslationPrompts.correct
        case .slack: TranslationPrompts.slack
        case .historyAnalyzer: LearningPromptContracts.historyAnalyzer
        case .questionGenerator: LearningPromptContracts.questionGenerator
        case .answerGrader: LearningPromptContracts.answerGrader
        case .sceneQuestionGenerator: LearningPromptContracts.sceneQuestionGenerator
        case .sceneAnswerGrader: LearningPromptContracts.sceneAnswerGrader
        }
    }

    public func storedPrompt(in defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: defaultsKey) ?? defaultPrompt
    }

    public func savePrompt(_ prompt: String, to defaults: UserDefaults = .standard) {
        if Self.learnKinds.contains(self), prompt == defaultPrompt {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(prompt, forKey: defaultsKey)
        }
    }
}

public struct PromptConfiguration: Sendable {
    public var translate: String
    public var correct: String
    public var slack: String

    public init(translate: String, correct: String, slack: String) {
        self.translate = translate
        self.correct = correct
        self.slack = slack
    }

    public static let defaults = PromptConfiguration(
        translate: TranslationPrompts.translate,
        correct: TranslationPrompts.correct,
        slack: TranslationPrompts.slack
    )

    public static func stored(in defaults: UserDefaults = .standard) -> PromptConfiguration {
        PromptConfiguration(
            translate: PromptKind.translate.storedPrompt(in: defaults),
            correct: PromptKind.correct.storedPrompt(in: defaults),
            slack: PromptKind.slack.storedPrompt(in: defaults)
        )
    }

    public func prompt(for mode: CommandMode) -> String {
        switch mode {
        case .translate: translate
        case .correct: correct
        case .slack: slack
        }
    }

    public func save(to defaults: UserDefaults = .standard) {
        PromptKind.translate.savePrompt(translate, to: defaults)
        PromptKind.correct.savePrompt(correct, to: defaults)
        PromptKind.slack.savePrompt(slack, to: defaults)
    }
}
