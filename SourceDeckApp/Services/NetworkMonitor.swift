import Network
import os

/// Whether the Mac has a network connection, so the automatic fetch waits
/// while offline instead of failing, with a warning, in every repository.
final class NetworkMonitor: Sendable {
    private let monitor = NWPathMonitor()
    /// Online until the first answer: a fetch that then fails says why.
    private let online = OSAllocatedUnfairLock(initialState: true)

    init() {
        monitor.pathUpdateHandler = { [online] path in
            online.withLock { $0 = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "SourceDeck.NetworkMonitor"))
    }

    deinit { monitor.cancel() }

    var isOnline: Bool { online.withLock { $0 } }
}
