import Foundation

/// Keeps the device's and Omarchy's text clipboards the same. The device goes first, so text copied in another app
/// replaces what Omarchy had when you come back. The side effects are passed in, so the rules can be tested on a Mac.
@MainActor final class OmarchyClipboardSync {
    static let enabledKey = "henge.omarchy.syncClipboard"
    nonisolated static let maxBytes = 1 << 20

    /// Changes with each copy in Linux, or 0 when its helper cannot tell. OmarchySession connects it.
    static var guestCopies: @MainActor () -> UInt32 = { 0 }

    enum Reply: Equatable { case done(String?), unavailable }

    struct Board {
        var changeCount: @MainActor () -> Int
        /// Nil when there is no text. iPadOS may ask the user first, so this is called once per change.
        var read: @MainActor () -> String?
        var write: @MainActor (String) -> Void
    }

    private let board: Board
    /// Sends text to Omarchy, or with nil asks for its text.
    private let exchange: @MainActor (String?) async -> Reply
    private var seen: Int?
    private var shared: String?
    private var unsent: String?
    private var guest: UInt64?
    private var fetched: UInt32 = 0

    init(board: Board, exchange: @escaping @MainActor (String?) async -> Reply) {
        self.board = board
        self.exchange = exchange
    }

    nonisolated static func canSend(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxBytes && !text.utf8.contains(0)
    }

    /// Pass a number that changes when Linux restarts.
    func step(guest: UInt64) async {
        if guest != self.guest {
            // A fresh Linux has an empty clipboard, so give it the shared text again.
            if unsent == nil { unsent = shared }
            shared = nil
            fetched = 0
            self.guest = guest
        }
        let change = board.changeCount()
        if change != seen {
            seen = change
            unsent = board.read().flatMap { Self.canSend($0) && $0 != shared ? $0 : nil }
        }
        if let text = unsent {
            guard case .done = await exchange(text) else { return } // kept for the next step
            shared = text
            unsent = nil
            return
        }
        let copies = Self.guestCopies()
        if copies != 0 && copies == fetched { return }
        guard case .done(let text) = await exchange(nil) else { return }
        fetched = copies
        guard let text, text != shared else { return }
        // A copy made here during the exchange is newer. The next step sends it.
        guard board.changeCount() == seen else { return }
        shared = text
        board.write(text)
        seen = board.changeCount()
    }
}
