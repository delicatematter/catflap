import CatflapShared
import Foundation
import XPC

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
            guard xpc_get_type(event) == XPC_TYPE_DICTIONARY else { return gone(core) }
            let request = XPCObject(raw: event)
            // A cancelled boot's `finish` asks for no answer.
            guard let reply = xpc_dictionary_create_reply(event) else {
                Task { try? await handle(request.raw, xpc_dictionary_create(nil, nil, 0), core) }
                return
            }
            let answer = XPCObject(raw: reply)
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
        let id = UUID(uuidString: XPCObject.string(m, "id"))
        switch XPCObject.string(m, "command") {
        case "boot":
            guard let id, let mode = GuestMode(rawValue: XPCObject.string(m, "mode")) else { throw CatflapError("bad boot") }
            var length = 0
            let config = xpc_dictionary_get_data(m, "config", &length).map { Data(bytes: $0, count: length) } ?? Data()
            let network = xpc_dictionary_dup_fd(m, "network"), console = xpc_dictionary_dup_fd(m, "console")
            let handles = (FileHandle(fileDescriptor: network, closeOnDealloc: true), FileHandle(fileDescriptor: console, closeOnDealloc: true))
            guard network >= 0, console >= 0 else { throw CatflapError("bad boot") }
            let request = VMRequest(
                mode: mode, image: XPCObject.string(m, "image"), setup: xpc_dictionary_get_string(m, "setup").map { String(cString: $0) },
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
            // Not through the actor: a VM's end must be seen even if it is stuck.
            await core.wait(id)
        case "requestStop":
            guard let id else { throw CatflapError("no id") }
            xpc_dictionary_set_bool(reply, "asked", try await core.requestStop(id))
        case "finish":
            guard let id else { throw CatflapError("no id") }
            // Before the actor: the dead-man must see it even if the actor is stuck.
            core.deadlines.stopping(id)
            xpc_dictionary_set_bool(reply, "diskFull", try await core.finish(id, keepBase: xpc_dictionary_get_bool(m, "keep")))
        case "leftovers":
            xpc_dictionary_set_string(reply, "names", await core.leftovers().joined(separator: "\n"))
        case "usage":
            // Not through the actor, like a ping.
            for (id, u) in core.usage() {
                let d = xpc_dictionary_create(nil, nil, 0)
                xpc_dictionary_set_int64(d, "cpu", u.cpuTime.nanoseconds)
                xpc_dictionary_set_uint64(d, "memory", u.memoryBytes)
                xpc_dictionary_set_int64(d, "at", u.at.nanoseconds)
                xpc_dictionary_set_value(reply, id.uuidString, d)
            }
        case "probe":
            for p in await core.probe() { xpc_dictionary_set_string(reply, p.target, p.result) }
        case "freeDisk":
            let free = try core.freeDisk()
            xpc_dictionary_set_uint64(reply, "now", free.now)
            xpc_dictionary_set_uint64(reply, "purging", free.purging)
        case "macState":
            let state = await core.macState()
            let bases = xpc_dictionary_create(nil, nil, 0)
            for (build, bytes) in state.bases { xpc_dictionary_set_uint64(bases, build, bytes) }
            xpc_dictionary_set_value(reply, "bases", bases)
            let images = xpc_dictionary_create(nil, nil, 0)
            for (build, bytes) in state.images { xpc_dictionary_set_uint64(images, build, bytes) }
            xpc_dictionary_set_value(reply, "images", images)
            let xcode = xpc_dictionary_create(nil, nil, 0)
            for (build, version) in state.xcode { xpc_dictionary_set_string(xcode, build, version) }
            xpc_dictionary_set_value(reply, "xcode", xcode)
            let bake = xpc_dictionary_create(nil, nil, 0)
            for (build, digest) in state.bake { xpc_dictionary_set_string(bake, build, digest) }
            xpc_dictionary_set_value(reply, "bake", bake)
            let built = xpc_dictionary_create(nil, nil, 0)
            for (build, date) in state.built { xpc_dictionary_set_double(built, build, date.timeIntervalSince1970) }
            xpc_dictionary_set_value(reply, "built", built)
        case "macReceive":
            let fd = xpc_dictionary_dup_fd(m, "image")
            guard fd >= 0 else { throw CatflapError("bad image") }
            let from = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try await core.macReceive(build: XPCObject.string(m, "build"), size: xpc_dictionary_get_int64(m, "size"), from: from)
        case "macReceiveXcode":
            let fd = xpc_dictionary_dup_fd(m, "archive")
            guard fd >= 0 else { throw CatflapError("bad archive") }
            let from = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try await core.macReceiveXcode(
                build: XPCObject.string(m, "build"), version: XPCObject.string(m, "version"), from: from)
        case "macAccept":
            try await core.macAccept(build: XPCObject.string(m, "build"))
        case "macKeep":
            try await core.macKeep(
                base: xpc_dictionary_get_string(m, "base").map { String(cString: $0) },
                image: xpc_dictionary_get_string(m, "image").map { String(cString: $0) })
        default:
            throw CatflapError("unknown command")
        }
    }

}
