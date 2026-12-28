import AppIntents
import NetworkExtension
import SwiftUI
import WidgetKit

@main
struct Controls: WidgetBundle {
    var body: some Widget { VPNControl() }
}

struct VPNControl: ControlWidget {
    static let kind = "vpn"
    @MainActor static let controller = TunnelController(
        appID: (Bundle.main.bundleIdentifier ?? "").split(separator: ".").dropLast().joined(separator: "."))

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: Provider()) { isOn in
            ControlWidgetToggle("FlClash", isOn: isOn, action: SetVPNIntent()) { on in
                Label(on ? "On" : "Off", image: "Logo")
            }
            .tint(.orange)
        }
        .displayName("FlClash")
        .description("Turns the VPN on or off.")
    }

    struct Provider: ControlValueProvider {
        let previewValue = false

        @MainActor func currentValue() async throws -> Bool {
            guard let status = try await controller.load()?.connection.status else { return false }
            return status.active || status == .connecting
        }
    }
}

struct SetVPNIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set VPN"
    static let isDiscoverable = false

    @Parameter(title: "On") var value: Bool

    @MainActor func perform() async throws -> some IntentResult {
        defer { ControlCenter.shared.reloadControls(ofKind: VPNControl.kind) }
        do {
            try await VPNControl.controller.request(value)
        } catch VPNError.notConfigured {
            throw ControlError.notConfigured
        } catch {
            if value { throw ControlError.failed(error.localizedDescription) }
            throw error
        }
        return .result()
    }
}

private enum ControlError: Error, CustomLocalizedStringResourceConvertible {
    case notConfigured, failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notConfigured: "Start the VPN in FlClash once first."
        case .failed(let reason): "The VPN did not start: \(reason)"
        }
    }
}
