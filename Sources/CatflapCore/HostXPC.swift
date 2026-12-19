import Foundation
import XPC

/// XPC objects are safe to use from any thread; this lets them cross tasks.
struct XPCObject: @unchecked Sendable {
    let raw: xpc_object_t
}

extension CatflapError {
    /// The VM host died, or was abandoned, while asked something.
    static let hostGone = CatflapError("the VM host stopped")
}

/// The app's side of the VM host: one XPC connection to the service in the
/// app bundle. A host that dies fails every pending ask; the next ask starts
/// a new host.
final class HostConnection: VMHost, @unchecked Sendable {
    private let make: @Sendable () -> xpc_connection_t
    private let lock = NSLock()
    private var connection: xpc_connection_t?

    convenience init(service: String) {
        self.init { xpc_connection_create(service, nil) }
    }

    init(make: @escaping @Sendable () -> xpc_connection_t) { self.make = make }

    private func current() -> xpc_connection_t {
        lock.withLock {
            if let c = connection { return c }
            let c = make()
            let box = XPCObject(raw: c)
            xpc_connection_set_event_handler(c) { [weak self] event in
                guard xpc_get_type(event) == XPC_TYPE_ERROR else { return }
                self?.drop(box)
            }
            xpc_connection_activate(c)
            connection = c
            return c
        }
    }

    private func drop(_ c: XPCObject) {
        lock.withLock { if connection === c.raw { connection = nil } }
        xpc_connection_cancel(c.raw)
    }

    func abandon() {
        guard let c = lock.withLock({ connection }) else { return }
        drop(XPCObject(raw: c))
    }

    private func message(_ command: String, _ id: UUID? = nil) -> xpc_object_t {
        let m = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(m, "command", command)
        if let id { xpc_dictionary_set_string(m, "id", id.uuidString) }
        return m
    }

    /// Sends `m` and waits for the answer. `onCancel` replaces giving up at
    /// once when the caller is cancelled.
    private func ask(_ m: xpc_object_t, onCancel: (@Sendable () -> Void)? = nil) async throws -> XPCObject {
        let answer = OneShot<XPCObject>()
        xpc_connection_send_message_with_reply(current(), m, nil) { reply in
            answer.set(HostService.decode(reply))
        }
        return try await withTaskCancellationHandler {
            try await answer.value()
        } onCancel: {
            if let onCancel { onCancel() } else { answer.set(.failure(CancellationError())) }
        }
    }

    func boot(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        let m = message("boot", id)
        xpc_dictionary_set_string(m, "mode", request.mode.rawValue)
        xpc_dictionary_set_string(m, "image", request.image)
        if let setup = request.setup { xpc_dictionary_set_string(m, "setup", setup) }
        request.config.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { xpc_dictionary_set_data(m, "config", base, bytes.count) }
        }
        xpc_dictionary_set_int64(m, "cpus", Int64(request.cpus))
        xpc_dictionary_set_int64(m, "memory", Int64(request.memoryGiB))
        xpc_dictionary_set_int64(m, "disk", Int64(request.diskGiB))
        xpc_dictionary_set_int64(m, "lifetime", request.lifetime.components.seconds)
        xpc_dictionary_set_fd(m, "network", network.fileDescriptor)
        xpc_dictionary_set_fd(m, "console", console.fileDescriptor)
        // Cancelled, the host ends the boot and answers it as cancelled.
        let finish = XPCObject(raw: message("finish", id))
        let reply = try await ask(m) { [self] in xpc_connection_send_message(current(), finish.raw) }
        return xpc_dictionary_get_bool(reply.raw, "fresh") ? .fresh : .running
    }

    func ping() async throws { _ = try await ask(message("ping")) }

    func wait(_ id: UUID) async throws -> Bool {
        xpc_dictionary_get_bool(try await ask(message("wait", id)).raw, "stopped")
    }

    func finish(_ id: UUID, keepBase: Bool) async throws {
        let m = message("finish", id)
        xpc_dictionary_set_bool(m, "keep", keepBase)
        _ = try await ask(m)
    }

    func leftovers() async throws -> [String] {
        let reply = try await ask(message("leftovers"))
        return HostService.string(reply.raw, "names").split(separator: "\n").map(String.init)
    }

    func probe() async throws -> [CheckReport.Probe] {
        let reply = try await ask(message("probe"))
        return ["network", "keychain"].map {
            CheckReport.Probe(kind: .host, target: $0, result: HostService.string(reply.raw, $0))
        }
    }
}

/// The VM host's side: serves a VMHostCore to the app that started it.
public enum HostService {
    nonisolated(unsafe) private static var served: VMHostCore?

    /// The XPC service's entry point.
    public static func main() -> Never {
        let core = VMHostCore.bundled()
        core.sweep()
        served = core
        Thread.detachNewThread {
            while true {
                sleep(1)
                core.checkDeadlines()
            }
        }
        xpc_main { peer in
            guard let core = HostService.served else { return xpc_connection_cancel(peer) }
            HostService.accept(peer, core: core, gone: HostService.exitAfterEnding)
        }
    }

    /// The app is gone, so no one times its VMs: none may run on. Exiting
    /// ends any VM that does not stop in time.
    static func exitAfterEnding(_ core: VMHostCore) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { exit(1) }
        Task {
            await core.endAll()
            exit(0)
        }
    }

    /// Serves one connection from the app. Any error on it means the app is
    /// gone or done, and `gone` runs.
    static func accept(_ peer: xpc_connection_t, core: VMHostCore, gone: @escaping @Sendable (VMHostCore) -> Void) {
        let p = XPCObject(raw: peer)
        xpc_connection_set_event_handler(peer) { event in
            guard xpc_get_type(event) == XPC_TYPE_DICTIONARY, let reply = xpc_dictionary_create_reply(event) else {
                return gone(core)
            }
            let request = XPCObject(raw: event), answer = XPCObject(raw: reply)
            Task {
                do {
                    try await handle(request.raw, answer.raw, core)
                } catch is CancellationError {
                    xpc_dictionary_set_bool(answer.raw, "cancelled", true)
                } catch is NoBase {
                    xpc_dictionary_set_bool(answer.raw, "noBase", true)
                } catch {
                    xpc_dictionary_set_string(answer.raw, "error", "\(error)")
                }
                xpc_connection_send_message(p.raw, answer.raw)
            }
        }
        xpc_connection_activate(peer)
    }

    private static func handle(_ m: xpc_object_t, _ reply: xpc_object_t, _ core: VMHostCore) async throws {
        let id = UUID(uuidString: string(m, "id"))
        switch string(m, "command") {
        case "boot":
            guard let id, let mode = GuestMode(rawValue: string(m, "mode")) else { throw CatflapError("bad boot") }
            var length = 0
            let config = xpc_dictionary_get_data(m, "config", &length).map { Data(bytes: $0, count: length) } ?? Data()
            let network = xpc_dictionary_dup_fd(m, "network"), console = xpc_dictionary_dup_fd(m, "console")
            let handles = (FileHandle(fileDescriptor: network, closeOnDealloc: true), FileHandle(fileDescriptor: console, closeOnDealloc: true))
            guard network >= 0, console >= 0 else { throw CatflapError("bad boot") }
            let request = VMRequest(
                mode: mode, image: string(m, "image"), setup: xpc_dictionary_get_string(m, "setup").map { String(cString: $0) },
                config: config, cpus: Int(xpc_dictionary_get_int64(m, "cpus")),
                memoryGiB: Int(xpc_dictionary_get_int64(m, "memory")), diskGiB: Int(xpc_dictionary_get_int64(m, "disk")),
                lifetime: .seconds(xpc_dictionary_get_int64(m, "lifetime")))
            guard request.cpus > 0, request.memoryGiB > 0, request.diskGiB > 0, request.lifetime > .zero else {
                throw CatflapError("bad boot")
            }
            core.deadlines.start(id, lifetime: request.lifetime)
            let booted = try await core.boot(id, request, network: handles.0, console: handles.1)
            xpc_dictionary_set_bool(reply, "fresh", booted == .fresh)
        case "ping":
            // Not through the actor: a long boot there must not look like a lost host.
            break
        case "wait":
            guard let id else { throw CatflapError("no id") }
            xpc_dictionary_set_bool(reply, "stopped", try await core.wait(id))
        case "finish":
            guard let id else { throw CatflapError("no id") }
            // Before the actor: the dead-man must see it even if the actor is stuck.
            core.deadlines.stopping(id)
            try await core.finish(id, keepBase: xpc_dictionary_get_bool(m, "keep"))
        case "leftovers":
            xpc_dictionary_set_string(reply, "names", await core.leftovers().joined(separator: "\n"))
        case "probe":
            for p in await core.probe() { xpc_dictionary_set_string(reply, p.target, p.result) }
        default:
            throw CatflapError("unknown command")
        }
    }

    /// An answer as the app reads it.
    static func decode(_ reply: xpc_object_t) -> Result<XPCObject, Error> {
        if xpc_get_type(reply) != XPC_TYPE_DICTIONARY { return .failure(CatflapError.hostGone) }
        if xpc_dictionary_get_bool(reply, "cancelled") { return .failure(CancellationError()) }
        if xpc_dictionary_get_bool(reply, "noBase") { return .failure(NoBase()) }
        if let e = xpc_dictionary_get_string(reply, "error") { return .failure(CatflapError(String(cString: e))) }
        return .success(XPCObject(raw: reply))
    }

    static func string(_ m: xpc_object_t, _ key: String) -> String {
        xpc_dictionary_get_string(m, key).map { String(cString: $0) } ?? ""
    }
}
