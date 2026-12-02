import Foundation
import MacTranslatorCore

private struct StreamOutcome: Sendable {
    let text: String
    let status: ChatTurn.Status
}

/// Consumes a chat stream the way `ChatViewModel.send()` does and cancels the
/// consuming task either before the first read or right after the first delta.
private func consumeAndCancel(
    _ client: OpenAIClient,
    cancelBeforeFirstRead: Bool
) async -> StreamOutcome {
    await Task {
        var text = ""
        var streamError: Error?
        if cancelBeforeFirstRead {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        do {
            for try await delta in client.streamResponse(
                apiKey: "sk-self-test-chat-state",
                model: "self-test-model",
                instructions: "self-test instructions",
                input: "self-test input"
            ) {
                text += delta
                withUnsafeCurrentTask { $0?.cancel() }
            }
        } catch {
            streamError = error
        }
        return StreamOutcome(
            text: text,
            status: .afterStream(error: streamError, isCancelled: Task.isCancelled)
        )
    }.value
}

private func appendTurn(
    to store: ChatHistoryStore,
    status: ChatTurn.Status,
    userText: String,
    assistantText: String
) throws -> (turnID: UUID, assistantID: UUID) {
    let turnID = UUID()
    let user = ChatMessage(role: .user, text: userText, mode: .correct, turnID: turnID)
    let assistant = ChatMessage(
        role: .assistant,
        text: assistantText,
        mode: .correct,
        turnID: turnID,
        createdAt: user.createdAt
    )
    try store.append(user)
    try store.append(assistant)
    try store.upsertTurn(
        ChatTurn(
            id: turnID,
            mode: .correct,
            userMessageID: user.id,
            assistantMessageID: assistant.id,
            createdAt: user.createdAt,
            completedAt: status == .streaming ? nil : user.createdAt,
            status: status,
            model: "self-test-model",
            promptFingerprint: "self-test"
        )
    )
    return (turnID, assistant.id)
}

/// Mirrors `ChatViewModel.flushHistory()`: only text the session changed is written back.
private func flush(
    _ state: ChatSessionState,
    messages: [ChatMessage],
    to store: ChatHistoryStore
) throws -> Int {
    let unsaved = state.unsavedMessages(in: messages)
    for message in unsaved {
        try store.updateText(id: message.id, text: message.text)
    }
    return unsaved.count
}

@MainActor
func runChatStateSelfTests() async {
    let firstRequest = UUID()
    let secondRequest = UUID()
    var session = ChatSessionState()
    expect(
        session.beginRequest(firstRequest) && session.isSending,
        "Chat 发送后进入 sending 状态"
    )
    expect(
        !session.beginRequest(secondRequest) && session.ownsConversation(firstRequest),
        "回答 streaming 期间再次发送会被拦下，进行中的请求不受影响"
    )
    expect(
        !session.endRequest(secondRequest) && session.isSending,
        "不是当前请求的任务结束时不会清除 sending 状态"
    )
    expect(
        session.endRequest(firstRequest) && !session.isSending,
        "当前请求结束后才清除 sending 状态"
    )
    expect(session.beginRequest(secondRequest), "上一个请求结束后可以再次发送")

    session.markUnsaved(UUID())
    session.reset()
    expect(
        !session.ownsConversation(secondRequest)
            && !session.isSending
            && session.unsavedMessageIDs.isEmpty,
        "Clear 让进行中的请求失效，并且不留下待保存的文本"
    )
    let requestAfterClear = UUID()
    session.beginRequest(requestAfterClear)
    expect(
        !session.endRequest(secondRequest) && session.ownsConversation(requestAfterClear),
        "Clear 之前的请求收尾时不会影响 Clear 之后的新请求"
    )

    expect(
        ChatTurn.Status.afterStream(error: nil, isCancelled: false) == .completed,
        "stream 正常结束且未取消时记为 completed"
    )
    expect(
        ChatTurn.Status.afterStream(
            error: URLError(.networkConnectionLost),
            isCancelled: false
        ) == .failed,
        "stream 抛出网络错误时记为 failed"
    )
    expect(
        ChatTurn.Status.afterStream(error: CancellationError(), isCancelled: false) == .cancelled
            && ChatTurn.Status.afterStream(error: URLError(.cancelled), isCancelled: true)
                == .cancelled,
        "取消时无论 stream 是否抛错都记为 cancelled"
    )

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("MacTranslatorChatState-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [OpenAIStubURLProtocol.self]
    let urlSession = URLSession(configuration: configuration)
    defer { urlSession.invalidateAndCancel() }
    let client = OpenAIClient(
        endpoint: URL(string: "https://self-test.invalid/v1/responses")!,
        session: urlSession,
        diagnosticLogger: DiagnosticLogger(
            directoryURL: directory.appendingPathComponent("logs", isDirectory: true)
        ),
        learningDebugStore: LearningDebugStore(
            maxEntries: 10,
            directoryURL: directory.appendingPathComponent("learning-debug", isDirectory: true)
        ),
        retryDelayNanoseconds: [0, 0, 0],
        backgroundPollIntervalNanoseconds: 0
    )

    OpenAIStubURLProtocol.configure([.partialTextThenConnectionLost("Partial")])
    let cancelledAfterText = await consumeAndCancel(client, cancelBeforeFirstRead: false)
    expect(
        cancelledAfterText.text == "Partial" && cancelledAfterText.status == .cancelled,
        "收到部分文字后取消：保留已收到的文字并记为 cancelled"
    )

    OpenAIStubURLProtocol.configure([.success("Must not be read")])
    let cancelledBeforeText = await consumeAndCancel(client, cancelBeforeFirstRead: true)
    expect(
        cancelledBeforeText.text.isEmpty && cancelledBeforeText.status == .cancelled,
        "一个字都没收到就取消：记为 cancelled，不会当作空回答完成"
    )

    do {
        let store = ChatHistoryStore(
            directoryURL: directory.appendingPathComponent("cancelled-turn", isDirectory: true)
        )
        let completed = try appendTurn(
            to: store,
            status: .completed,
            userText: "He go to office yesterday.",
            assistantText: "He went to the office yesterday."
        )
        _ = try appendTurn(
            to: store,
            status: cancelledAfterText.status,
            userText: "She dont like coffee.",
            assistantText: cancelledAfterText.text
        )
        let learningTurnIDs = try store.learningSourceTurns().map(\.id)
        let savedTexts = try store.load().map(\.text)
        expect(
            learningTurnIDs == [completed.turnID],
            "被取消的 Chat turn 不会进入 Learn 的历史分析"
        )
        expect(
            savedTexts.contains(cancelledAfterText.text),
            "被取消的回答仍保留已收到的部分文字"
        )
    } catch {
        failures += 1
        print("✗ Chat 取消状态自检出错：\(error.localizedDescription)")
    }

    do {
        let store = ChatHistoryStore(
            directoryURL: directory.appendingPathComponent("stale-snapshot", isDirectory: true)
        )
        let turn = try appendTurn(
            to: store,
            status: .streaming,
            userText: "synthetic question",
            assistantText: ""
        )
        func savedReply() throws -> String? {
            try store.loadRecent(limit: 200).first { $0.id == turn.assistantID }?.text
        }

        var windowA = ChatSessionState()
        windowA.beginRequest(turn.turnID)
        var messagesA = try store.loadRecent(limit: 200)

        // Window B opens while the reply is still an empty placeholder.
        let windowB = ChatSessionState()
        let snapshotB = try store.loadRecent(limit: 200)
        expect(
            snapshotB.first { $0.id == turn.assistantID }?.text == "",
            "第二个窗口加载到的回答还是空占位"
        )

        // Window A streams the reply and saves it.
        if let index = messagesA.firstIndex(where: { $0.id == turn.assistantID }) {
            messagesA[index].text = "complete"
        }
        windowA.markUnsaved(turn.assistantID)
        let writtenByA = try flush(windowA, messages: messagesA, to: store)
        windowA.markSaved(turn.assistantID)
        windowA.endRequest(turn.turnID)
        let replyAfterA = try savedReply()
        expect(
            writtenByA == 1 && replyAfterA == "complete",
            "窗口 flush 时会写入自己改过的回答"
        )

        // Window B flushes (Export, first History load, or quit).
        let writtenByB = try flush(windowB, messages: snapshotB, to: store)
        let replyAfterB = try savedReply()
        let exportURL = directory.appendingPathComponent("stale-snapshot-export.json")
        try store.exportJSON(to: exportURL)
        let exportedReply = try JSONDecoder()
            .decode([ChatMessage].self, from: Data(contentsOf: exportURL))
            .first { $0.id == turn.assistantID }?.text
        expect(
            writtenByB == 0 && replyAfterB == "complete" && exportedReply == "complete",
            "第二个窗口的旧快照 flush 后，已保存的完整回答不会被覆盖"
        )
        let writtenByAAgain = try flush(windowA, messages: messagesA, to: store)
        expect(writtenByAAgain == 0, "已保存的回答不会在之后的 flush 里重复写入")
    } catch {
        failures += 1
        print("✗ Chat 多窗口快照自检出错：\(error.localizedDescription)")
    }
}
