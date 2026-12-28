import Foundation
#if os(Linux)
import CEpoll
#endif

/// Calls `ready` on `queue` while `fd` has something to read (with `writing`:
/// room to write), until the source is canceled. `canceled` then runs there;
/// only from then on may `fd` be closed.
///
/// Every pipe or socket whose other end can close has to be watched through
/// this. On Linux, libdispatch before 6.4.2 crashes now and then when that
/// happens: on a hangup it frees its record of the descriptor on `queue`,
/// while its manager thread still reads it (swift-corelibs-libdispatch#949).
/// An epoll descriptor that holds `fd` is ready at the same times and never
/// reports a hangup, so libdispatch gets that one. Without a free descriptor
/// it gets `fd` itself.
func descriptorSource(_ fd: Int32, writing: Bool = false, queue: DispatchQueue,
                      ready: @escaping () -> Void, canceled: @escaping () -> Void) -> DispatchSourceProtocol {
    #if os(Linux)
    let epoll = epoll_create1(Int32(EPOLL_CLOEXEC))
    var event = epoll_event()
    event.events = writing ? EPOLLOUT.rawValue : EPOLLIN.rawValue
    _ = epoll_ctl(epoll, EPOLL_CTL_ADD, fd, &event)
    #else
    let epoll: Int32 = -1
    #endif
    let source: DispatchSourceProtocol
    if writing, epoll < 0 {
        source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
    } else {
        source = DispatchSource.makeReadSource(fileDescriptor: epoll < 0 ? fd : epoll, queue: queue)
    }
    source.setCancelHandler {
        if epoll >= 0 { close(epoll) }
        canceled()
    }
    source.setEventHandler(handler: ready)
    source.resume()
    return source
}
