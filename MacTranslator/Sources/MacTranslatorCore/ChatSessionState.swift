import Foundation

/// Request ownership and unsaved-text bookkeeping for one chat view model.
///
/// Several view models can share one history database (one per window), so a
/// view model may only write back message text that it changed itself.
public struct ChatSessionState: Equatable, Sendable {
    public private(set) var activeRequestID: UUID?
    public private(set) var unsavedMessageIDs: Set<UUID> = []

    public init() {}

    public var isSending: Bool {
        activeRequestID != nil
    }

    /// Returns `false` and leaves the running request in place when one is already active.
    @discardableResult
    public mutating func beginRequest(_ requestID: UUID) -> Bool {
        guard activeRequestID == nil else { return false }
        activeRequestID = requestID
        return true
    }

    /// A request that no longer owns the conversation (Clear ran, or a newer
    /// request started after it) must not save, notify, or change sending state.
    public func ownsConversation(_ requestID: UUID) -> Bool {
        activeRequestID == requestID
    }

    /// Returns `false` without changing anything when `requestID` is not the active request.
    @discardableResult
    public mutating func endRequest(_ requestID: UUID) -> Bool {
        guard activeRequestID == requestID else { return false }
        activeRequestID = nil
        return true
    }

    public mutating func markUnsaved(_ messageID: UUID) {
        unsavedMessageIDs.insert(messageID)
    }

    public mutating func markSaved(_ messageID: UUID) {
        unsavedMessageIDs.remove(messageID)
    }

    public func unsavedMessages(in messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter { unsavedMessageIDs.contains($0.id) }
    }

    /// Clear: the running request loses the conversation and nothing is left to save.
    public mutating func reset() {
        activeRequestID = nil
        unsavedMessageIDs.removeAll()
    }
}

extension ChatTurn.Status {
    /// Cancelling the task that consumes a response stream usually ends the
    /// iteration normally instead of throwing, so cancellation has to be
    /// checked explicitly before a turn is treated as completed.
    public static func afterStream(error: Error?, isCancelled: Bool) -> ChatTurn.Status {
        if isCancelled || error is CancellationError {
            return .cancelled
        }
        return error == nil ? .completed : .failed
    }
}
