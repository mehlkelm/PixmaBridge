import dnssd
import Foundation

/// Finds Canon devices on the local network by the BJNP service they announce,
/// and reports the host name of each.
nonisolated final class DeviceBrowser: @unchecked Sendable {
    private static let serviceType = "_canon-bjnp1._tcp"

    private let queue = DispatchQueue(label: "ch.zoziapps.PixmaBridge.browser")
    private let found: @Sendable (String) -> Void
    private var browsing: DNSServiceRef?
    private var resolving: [DNSServiceRef] = []

    init(found: @escaping @Sendable (String) -> Void) {
        self.found = found
    }

    func start() {
        queue.async { [self] in
            guard browsing == nil else { return }
            let context = Unmanaged.passUnretained(self).toOpaque()
            let error = DNSServiceBrowse(&browsing, 0, 0, Self.serviceType, nil, { _, flags, interface, error, name, type, domain, context in
                guard error == kDNSServiceErr_NoError, flags & kDNSServiceFlagsAdd != 0,
                      let name, let type, let domain, let context
                else { return }
                Unmanaged<DeviceBrowser>.fromOpaque(context).takeUnretainedValue()
                    .resolve(name: name, type: type, domain: domain, interface: interface)
            }, context)
            if error == kDNSServiceErr_NoError, let browsing {
                DNSServiceSetDispatchQueue(browsing, queue)
            } else {
                Log.error("browsing for devices failed (\(error))")
            }
        }
    }

    func stop() {
        queue.async { [self] in
            (resolving + [browsing].compactMap { $0 }).forEach(DNSServiceRefDeallocate)
            resolving = []
            browsing = nil
        }
    }

    /// Runs on `queue`, from the browse callback.
    private func resolve(name: UnsafePointer<CChar>, type: UnsafePointer<CChar>, domain: UnsafePointer<CChar>, interface: UInt32) {
        var reference: DNSServiceRef?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let error = DNSServiceResolve(&reference, 0, interface, name, type, domain, { _, _, _, error, _, host, _, _, _, context in
            guard error == kDNSServiceErr_NoError, let host, let context else { return }
            var name = String(cString: host)
            if name.hasSuffix(".") { name.removeLast() }
            Unmanaged<DeviceBrowser>.fromOpaque(context).takeUnretainedValue().found(name)
        }, context)
        if error == kDNSServiceErr_NoError, let reference {
            DNSServiceSetDispatchQueue(reference, queue)
            resolving.append(reference)
        }
    }
}
