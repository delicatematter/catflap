import CatflapShared
import Foundation
import XPC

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
            answer.set(Self.decode(reply))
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

    func freeDisk() async throws -> FreeDisk {
        let reply = try await ask(message("freeDisk")).raw
        return FreeDisk(now: xpc_dictionary_get_uint64(reply, "now"), purging: xpc_dictionary_get_uint64(reply, "purging"))
    }

    func wait(_ id: UUID) async throws -> Bool {
        xpc_dictionary_get_bool(try await ask(message("wait", id)).raw, "stopped")
    }

    func requestStop(_ id: UUID) async throws -> Bool {
        xpc_dictionary_get_bool(try await ask(message("requestStop", id)).raw, "asked")
    }

    func finish(_ id: UUID, keepBase: Bool) async throws -> Bool {
        let m = message("finish", id)
        xpc_dictionary_set_bool(m, "keep", keepBase)
        return xpc_dictionary_get_bool(try await ask(m).raw, "diskFull")
    }

    func leftovers() async throws -> [String] {
        let reply = try await ask(message("leftovers"))
        return XPCObject.string(reply.raw, "names").split(separator: "\n").map(String.init)
    }

    func usage() async throws -> [UUID: VMUsage] {
        let reply = try await ask(message("usage"))
        var out: [UUID: VMUsage] = [:]
        xpc_dictionary_apply(reply.raw) { key, value in
            guard let id = UUID(uuidString: String(cString: key)), xpc_get_type(value) == XPC_TYPE_DICTIONARY else {
                return true
            }
            let cpu = xpc_dictionary_get_int64(value, "cpu"), at = xpc_dictionary_get_int64(value, "at")
            guard cpu >= 0, at >= 0 else { return true }
            out[id] = VMUsage(
                cpuTime: .nanoseconds(cpu), memoryBytes: xpc_dictionary_get_uint64(value, "memory"), at: .nanoseconds(at))
            return true
        }
        return out
    }

    func probe() async throws -> [CheckReport.Probe] {
        let reply = try await ask(message("probe"))
        return [CheckReport.Probe(kind: .host, target: "network", result: XPCObject.string(reply.raw, "network"))]
    }

    func macState() async throws -> MacState {
        let reply = try await ask(message("macState"))
        var state = MacState()
        for (field, path) in [("bases", \MacState.bases), ("images", \MacState.images)] {
            guard let dict = xpc_dictionary_get_value(reply.raw, field), xpc_get_type(dict) == XPC_TYPE_DICTIONARY else { continue }
            xpc_dictionary_apply(dict) { key, value in
                state[keyPath: path][String(cString: key)] = xpc_uint64_get_value(value)
                return true
            }
        }
        if let dict = xpc_dictionary_get_value(reply.raw, "built"), xpc_get_type(dict) == XPC_TYPE_DICTIONARY {
            xpc_dictionary_apply(dict) { key, value in
                state.built[String(cString: key)] = Date(timeIntervalSince1970: xpc_double_get_value(value))
                return true
            }
        }
        for (field, path) in [("xcode", \MacState.xcode), ("bake", \MacState.bake)] {
            guard let dict = xpc_dictionary_get_value(reply.raw, field), xpc_get_type(dict) == XPC_TYPE_DICTIONARY else { continue }
            xpc_dictionary_apply(dict) { key, value in
                if let v = xpc_string_get_string_ptr(value) { state[keyPath: path][String(cString: key)] = String(cString: v) }
                return true
            }
        }
        return state
    }

    func macReceive(build: String, size: Int64, from: FileHandle) async throws {
        let m = message("macReceive")
        xpc_dictionary_set_string(m, "build", build)
        xpc_dictionary_set_int64(m, "size", size)
        xpc_dictionary_set_fd(m, "image", from.fileDescriptor)
        _ = try await ask(m)
    }

    func macReceiveXcode(build: String, version: String, from: FileHandle) async throws {
        let m = message("macReceiveXcode")
        xpc_dictionary_set_string(m, "build", build)
        xpc_dictionary_set_string(m, "version", version)
        xpc_dictionary_set_fd(m, "archive", from.fileDescriptor)
        _ = try await ask(m)
    }

    func macAccept(build: String) async throws {
        let m = message("macAccept")
        xpc_dictionary_set_string(m, "build", build)
        _ = try await ask(m)
    }

    func macKeep(base: String?, image: String?) async throws {
        let m = message("macKeep")
        if let base { xpc_dictionary_set_string(m, "base", base) }
        if let image { xpc_dictionary_set_string(m, "image", image) }
        _ = try await ask(m)
    }

    /// An answer as the app reads it.
    private static func decode(_ reply: xpc_object_t) -> Result<XPCObject, Error> {
        if xpc_get_type(reply) != XPC_TYPE_DICTIONARY { return .failure(CatflapError.hostGone) }
        if xpc_dictionary_get_bool(reply, "cancelled") { return .failure(CancellationError()) }
        if xpc_dictionary_get_bool(reply, "noBase") { return .failure(NoBase()) }
        if let e = xpc_dictionary_get_string(reply, "error") { return .failure(CatflapError(String(cString: e))) }
        return .success(XPCObject(raw: reply))
    }
}

extension CatflapError {
    /// The VM host died, or was abandoned, while asked something.
    static let hostGone = CatflapError("the VM host stopped")
}
