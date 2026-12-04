import Foundation
import MysticCore

/// Bonjour discovery that hands out the PC's IPv4 address, not its .local name.
/// The engine opens a new connection, and looks the name up again, for every request, and on
/// Apple TV a .local lookup can fail between two steps of pairing; an address can't. Moonlight
/// keeps addresses too. Without an IPv4 address the name is still offered.
@MainActor
final class AddressDiscovery: NSObject, HostDiscoveryTransport {
    /// Each find, address and failure, for the session log.
    var note: (@MainActor (String) -> Void)?
    /// Each PC's IPv4 address as it resolves.
    var found: (@MainActor (String) -> Void)?
    private var browser: NetServiceBrowser?
    private var services: [String:NetService] = [:]
    private var resolved: [String:DiscoveredHost] = [:]
    private var update: (@MainActor ([DiscoveredHost]) -> Void)?
    private var status: (@MainActor (String) -> Void)?
    /// tvOS stops a browser when the app goes to the background; a failed one starts again.
    private var retry: Task<Void,Never>?
    private var failures=0

    func start(update: @escaping @MainActor ([DiscoveredHost]) -> Void,status: @escaping @MainActor (String) -> Void) {
        stop();self.update=update;self.status=status;failures=0
        browse()
    }
    func stop() {
        retry?.cancel();retry=nil
        endBrowsing()
        update=nil;status=nil
    }
    private func browse() {
        endBrowsing()
        let browser=NetServiceBrowser();self.browser=browser
        browser.delegate=self;browser.searchForServices(ofType:"_nvstream._tcp.",inDomain:"local.")
    }
    private func endBrowsing() {
        browser?.delegate=nil;browser?.stop();browser=nil
        for service in services.values { service.delegate=nil;service.stop() }
        services.removeAll();resolved.removeAll()
    }
    private func key(_ service: NetService) -> String { "\(service.domain)|\(service.type)|\(service.name)" }
    private func publish() { update?(Array(resolved.values));status?("Browsing your LAN • \(resolved.count) service\(resolved.count == 1 ? "" : "s") found") }

    /// The first IPv4 address in a resolved service's socket addresses, skipping link-local ones.
    nonisolated static func ipv4(_ addresses: [Data]) -> String? {
        for data in addresses {
            let address: String?=data.withUnsafeBytes { raw in
                guard raw.count >= MemoryLayout<sockaddr_in>.size,
                      raw.loadUnaligned(as:sockaddr.self).sa_family == sa_family_t(AF_INET) else { return nil }
                var addr=raw.loadUnaligned(as:sockaddr_in.self).sin_addr
                var text=[CChar](repeating:0,count:Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET,&addr,&text,socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
                return String(cString:text)
            }
            if let address,!address.hasPrefix("169.254.") { return address }
        }
        return nil
    }
}

extension AddressDiscovery: @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    func netServiceBrowserWillSearch(_ browser: NetServiceBrowser) {
        guard self.browser === browser else { return }
        note?("Discovery: browsing for _nvstream._tcp.")
    }
    func netServiceBrowser(_ browser: NetServiceBrowser,didFind service: NetService,moreComing: Bool) {
        guard self.browser === browser,services.count < 64 else { return }
        let key=key(service)
        guard services[key] == nil else { return }
        note?("Discovery: found \(service.name), resolving.")
        services[key]=service;service.delegate=self;service.resolve(withTimeout:5)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser,didRemove service: NetService,moreComing: Bool) {
        guard self.browser === browser else { return }
        let key=key(service)
        note?("Discovery: \(service.name) left the network.")
        if let old=services.removeValue(forKey:key) { old.delegate=nil;old.stop() }
        resolved.removeValue(forKey:key);publish()
    }
    func netServiceDidResolveAddress(_ service: NetService) {
        let key=key(service)
        guard services[key] === service else { return }
        let ipv4=Self.ipv4(service.addresses ?? [])
        let host=ipv4.flatMap { DiscoveredHost(serviceName:service.name,hostName:$0,port:service.port) }
            ?? DiscoveredHost(serviceName:service.name,hostName:service.hostName,port:service.port)
        note?("Discovery: \(service.name) is \(service.hostName ?? "no host name") at \(ipv4 ?? "no IPv4 address"), port \(service.port).")
        guard let host else { return }
        if let ipv4 { found?(ipv4) }
        resolved[key]=host;publish()
    }
    func netService(_ service: NetService,didNotResolve errorDict: [String:NSNumber]) {
        guard services[key(service)] === service else { return }
        note?("Discovery: \(service.name) did not resolve (\(errorDict[NetService.errorCode]?.intValue ?? 0)).")
        resolved.removeValue(forKey:key(service));publish()
    }
    func netServiceBrowser(_ browser: NetServiceBrowser,didNotSearch errorDict: [String:NSNumber]) {
        guard self.browser === browser else { return }
        let code=errorDict[NetService.errorCode]?.intValue ?? 0
        failures += 1
        note?("Discovery: browsing failed (\(code)), attempt \(failures).")
        status?("LAN discovery unavailable (\(code)). Trying again; you can also enter an address.")
        guard failures < 20 else { return }
        retry?.cancel()
        retry=Task { [weak self] in
            do { try await Task.sleep(for:.seconds(3)) } catch { return }
            guard let self,self.update != nil else { return }
            self.browse()
        }
    }
}
