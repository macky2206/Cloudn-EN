// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import Network
import WebKit

extension WKWebsiteDataStore {
    /// Embedded web pages also use the in-app proxy (Settings › Network Proxy); follows the system when unset
    @MainActor
    func useAppProxy() {
        proxyConfigurations = NetworkProxy.current?.proxyConfiguration.map { [$0] } ?? []
    }
}
