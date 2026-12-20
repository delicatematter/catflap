import Dispatch
import Foundation

/// Turns TERM and INT into a call on `queue`, so a stop signal takes the
/// same path as Quit. Left to its default action, a signal ends the process
/// at once and leaves the GitHub session and its jobs open.
public final class StopSignals {
    private let sources: [(Int32, any DispatchSourceSignal)]

    public init(
        _ signals: [Int32] = [SIGTERM, SIGINT], queue: DispatchQueue = .main,
        _ stop: @escaping @Sendable () -> Void
    ) {
        sources = signals.map { sig in
            // The source still hears an ignored signal.
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler(handler: stop)
            source.resume()
            return (sig, source)
        }
    }

    deinit {
        for (sig, source) in sources {
            source.cancel()
            signal(sig, SIG_DFL)
        }
    }
}
