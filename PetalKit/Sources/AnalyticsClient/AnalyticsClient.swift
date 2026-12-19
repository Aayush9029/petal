import Dependencies
import DependenciesMacros
import Foundation
import Shared
import Sharing

@DependencyClient
public struct AnalyticsClient: Sendable {
    public var track: @Sendable (_ event: AnalyticsEvent) -> Void = { _ in }
}

extension AnalyticsClient: DependencyKey {
    public static var liveValue: Self {
        guard let token = Bundle.main.object(forInfoDictionaryKey: "PetalPostHogProjectToken") as? String,
              token.hasPrefix("phc_")
        else { return Self(track: { _ in }) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        return posthog(token: token, context: .current) { request in
            session.dataTask(with: request) { _, _, _ in }.resume()
        }
    }

    static func posthog(
        token: String,
        context: AnalyticsContext,
        post: @escaping @Sendable (URLRequest) -> Void
    ) -> Self {
        let isEnabled = SharedReader(.shareUsageData)
        let installID = Shared(.analyticsInstallID)
        return Self { event in
            guard isEnabled.wrappedValue else { return }
            let distinctID = installID.withLock { id in
                if id.isEmpty { id = UUID().uuidString }
                return id
            }
            var properties: [String: Any] = [
                "app_version": context.appVersion,
                "app_build": context.appBuild,
                "macos_version": context.macOSVersion,
                "architecture": context.architecture,
                "$process_person_profile": false,
            ]
            properties.merge(event.properties) { _, new in new }
            guard let body = try? JSONSerialization.data(withJSONObject: [
                "api_key": token,
                "distinct_id": distinctID,
                "event": event.name,
                "properties": properties,
            ]) else { return }
            var request = URLRequest(url: URL(string: "https://us.i.posthog.com/i/v0/e/")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Petal", forHTTPHeaderField: "User-Agent")
            request.httpBody = body
            post(request)
        }
    }
}

extension AnalyticsClient: TestDependencyKey {
    public static var testValue: Self { Self(track: { _ in }) }
    public static var previewValue: Self { testValue }
}

public extension DependencyValues {
    var analyticsClient: AnalyticsClient {
        get { self[AnalyticsClient.self] }
        set { self[AnalyticsClient.self] = newValue }
    }
}

struct AnalyticsContext: Sendable {
    let appVersion: String
    let appBuild: String
    let macOSVersion: String
    let architecture: String

    static var current: Self {
        let info = Bundle.main.infoDictionary ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return Self(
            appVersion: info["CFBundleShortVersionString"] as? String ?? "",
            appBuild: info["CFBundleVersion"] as? String ?? "",
            macOSVersion: "\(os.majorVersion).\(os.minorVersion)",
            architecture: architecture
        )
    }
}
