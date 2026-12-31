import Darwin

final class Reservation {
    private var fd: Int32
    let port: Int

    init(listening: Bool) throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var addr = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        addr.sin_len = UInt8(size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, size) == 0 && (!listening || listen(socketFD, 1) == 0) && getsockname(socketFD, $0, &size) == 0
            }
        }
        guard ok, UInt16(bigEndian: addr.sin_port) > 29000 else {
            close(socketFD)
            throw DesktopError("Could not reserve an isolated test port.")
        }
        fd = socketFD
        port = Int(UInt16(bigEndian: addr.sin_port))
    }

    func release() {
        if fd >= 0 { close(fd); fd = -1 }
    }

    deinit { release() }
}
