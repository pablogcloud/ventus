import AppKit
import SwiftUI

struct PopoverView: View {
    @ObservedObject var observer: DaemonClientObserver
    @Binding var showMainWindow: Bool
    // One-time authorization: once granted, profile switches arm/drive the
    // fans directly with no per-action confirmation.
    @AppStorage("controlAuthorized") private var controlAuthorized = false
    @StateObject private var loginItem = LoginItem()
    @State private var pendingProfile: String?
    @State private var actionTask: Task<Void, Never>?
    @State private var actionGeneration = 0
    @State private var actionError: String?
    @State private var optimisticSelection: String?
    @AppStorage(UpdateChecker.defaultsKey) private var checksForUpdates = true
    @State private var availableUpdate: UpdateChecker.Outcome?
    @Environment(\.openWindow) private var openWindow

    #if DEBUG
    // Same token gate as AppDelegate's debug observer: the command must carry
    // the secret from ~/.ventus-debug, re-validated per event. DEBUG only —
    // compiled out of release builds.
    private static let debugTokenPath = NSString(string: "~/.ventus-debug").expandingTildeInPath
    private static let debugToken: String? = {
        guard let token = try? String(contentsOfFile: debugTokenPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !token.isEmpty else { return nil }
        return token
    }()
    #endif

    var body: some View {
        Group {
            if let status = observer.status {
                connectedContent(status)
            } else {
                VStack(spacing: 12) {
                    unreachableContent
                    preferenceRows
                }
            }
        }
        .padding(15)
        .frame(width: 330)
        .foregroundStyle(VentusPalette.ink)
        // No SwiftUI shadow, and no transparent margin to hold one: the window
        // draws it. AppKit derives a borderless window's shadow from its
        // backing alpha, which is now exactly the rounded card because the
        // glass is clipped to that shape — so the shadow follows the corners
        // for free, and cannot be clipped by the layer that casts it.
        .ventusGlass(radius: VentusMetrics.panelCornerRadius)
        .onChange(of: observer.status?.isFanControlAvailable ?? true) { _, isAvailable in
            if !isAvailable {
                pendingProfile = nil
            }
        }
        .background(debugOpenMainListener)
        // Runs once per panel presentation, off the main actor, and is
        // cancelled with the view. A failure — offline, DNS, garbage manifest —
        // leaves `availableUpdate` nil and the row simply never appears.
        .task(id: checksForUpdates) {
            guard checksForUpdates, !observer.offline else { availableUpdate = nil; return }
            // Runs on every panel presentation; UpdateChecker throttles the
            // actual request. A nil result means "no news" — throttled, offline
            // or a bad manifest — and must not erase what we already know.
            if let outcome = await UpdateChecker.check(), !Task.isCancelled, checksForUpdates {
                availableUpdate = outcome
            }
        }
    }

    /// DEBUG-only listener for the tooling openMain command; empty in release.
    @ViewBuilder
    private var debugOpenMainListener: some View {
        #if DEBUG
        Color.clear
            .onReceive(
                DistributedNotificationCenter.default()
                    .publisher(for: Notification.Name("com.formm.ventus.debug.command"))
            ) { note in
                guard let token = Self.debugToken,
                      note.object as? String == "\(token):openMain",
                      (try? String(contentsOfFile: Self.debugTokenPath, encoding: .utf8))?
                          .trimmingCharacters(in: .whitespacesAndNewlines) == token
                else { return }
                openMainWindow()
            }
        #else
        EmptyView()
        #endif
    }

    private func connectedContent(_ status: TelemetrySnapshot) -> some View {
        VStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Ventus")
                    .font(VentusFont.display(15, weight: .bold))
                    .foregroundStyle(VentusPalette.ink)
                Spacer()
                Text(headerMeta(status))
                    .font(VentusFont.body(12))
                    .foregroundStyle(VentusPalette.ink2)
            }

            profileSelector(status)

            if status.isFanControlAvailable || !status.fans.isEmpty {
                fanCards(status)
            }

            ReasonPill(text: reasonText(status))

            if status.isFanControlAvailable {
                armControls(status)
            } else {
                Text(status.mode == "recovery" || status.fault != nil ? "Fan control unavailable" : "Monitor-only · no fans on this Mac")
                    .font(VentusFont.body(11, weight: .medium))
                    .foregroundStyle(VentusPalette.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            preferenceRows
            if checksForUpdates { updateRow }

            Button {
                openMainWindow()
            } label: {
                HStack {
                    Text("Open Ventus…")
                    Spacer()
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 10, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(VentusButtonStyle(kind: .secondary))
        }
    }

    /// Appears only when a newer build exists, and takes zero space otherwise.
    /// Deliberately quiet: whether your Mac is throttling matters more than a
    /// point release, so this sits below the controls, reuses the same well
    /// surface as the login row, and spends the accent only on the action. No
    /// menu-bar badge, no modal, no red — nothing about a $4.99 fan utility
    /// update earns an interruption.
    @ViewBuilder
    private var updateRow: some View {
        if case let .updateAvailable(version, url, _) = availableUpdate {
            HStack(spacing: 8) {
                Text("Version \(version) is available")
                    .font(VentusFont.body(12, weight: .medium))
                    .foregroundStyle(VentusPalette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Text("Get it")
                        .font(VentusFont.body(11, weight: .semibold))
                        .foregroundStyle(VentusPalette.accentDeep)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background { Capsule().fill(VentusPalette.accentTint) }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Open iventus.app to download Ventus \(version)")
                .accessibilityLabel("Download Ventus version \(version)")
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(VentusPalette.well)
            }
        }
    }

    private var preferenceRows: some View {
        VStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { loginItem.isEnabled },
                set: { loginItem.setEnabled($0) }
            )) {
                Text("Launch Ventus at login").frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle(isOn: $checksForUpdates) {
                Text("Check for updates").frame(maxWidth: .infinity, alignment: .leading)
            }
            .help("Check iventus.app for new versions up to once every six hours.")
        }
        .toggleStyle(.switch)
        .tint(VentusPalette.accent)
        .font(VentusFont.body(12, weight: .medium))
        .foregroundStyle(VentusPalette.ink)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VentusPalette.well)
        }
        .onAppear { loginItem.refresh() }
    }

    private var unreachableContent: some View {
        VentusUnavailableState(
            title: "Daemon Unreachable",
            message: observer.errorMessage
                ?? "The Ventus service is not responding. Fan state is unverified.",
            buttonTitle: "Open Ventus",
            action: openMainWindow
        )
        .frame(maxWidth: .infinity)
    }

    private func profileSelector(_ status: TelemetrySnapshot) -> some View {
        HStack(spacing: 4) {
            profileButton(key: "quiet", title: "Quiet", status: status)
            profileButton(key: "balanced", title: "Balanced", status: status)
            profileButton(key: "performance", title: "Perf", status: status)
            profileButton(key: "auto-apple", title: "Auto", status: status)
        }
        .padding(3)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(VentusPalette.lift)
        }
    }

    /// The segment the user just clicked, shown selected IMMEDIATELY while the
    /// daemon transaction is in flight — the XPC round-trip + 2s poll delay
    /// otherwise makes a click feel ignored. Cleared when daemon truth
    /// confirms it, or on failure (reverting to truth).
    private func daemonSelection(_ status: TelemetrySnapshot) -> String {
        if status.mode == "armed" { return status.activeProfile }
        return status.mode == "observe" ? "auto-apple" : ""
    }

    private func profileButton(
        key: String,
        title: String,
        status: TelemetrySnapshot
    ) -> some View {
        VentusSegmentButton(
            title: title,
            isSelected: (optimisticSelection ?? daemonSelection(status)) == key,
            isEnabled: status.isFanControlAvailable && (key == "auto-apple" || ["observe", "armed"].contains(status.mode)),
            action: { select(profile: key) }
        )
    }

    private func select(profile key: String) {
        if key == "auto-apple" {
            pendingProfile = nil
            optimisticSelection = key
            enqueueAction { gen in
                let ok = await observer.disarm()
                guard gen == actionGeneration else { return }
                actionError = ok ? nil : (observer.errorMessage ?? "Could not confirm release. Check the service status.")
                if !ok { optimisticSelection = nil }
            }
        } else if !controlAuthorized {
            // No animation: animated height changes feed preferredContentSize →
            // window resize → constraint re-layout in a loop until the stack
            // overflows (reproduced by clicking Perf unauthorized).
            pendingProfile = key
        } else {
            pendingProfile = nil
            optimisticSelection = key
            enqueueAction { gen in await activate(key, generation: gen) }
        }
    }

    /// Runs one control transaction strictly AFTER any in-flight one finishes
    /// (Task.cancel cannot retract an XPC call that's already been sent, so
    /// ordering — not cancellation — is what prevents a stale arm from landing
    /// after a later disarm). The generation token makes superseded
    /// transactions no-op at every step boundary.
    private func enqueueAction(_ body: @escaping (Int) async -> Void) {
        actionGeneration += 1
        let gen = actionGeneration
        // actionError is NOT cleared here: a failed-restore warning stays valid
        // until the new transaction reports its own outcome (which overwrites
        // or clears it, generation-guarded). controlCall guarantees every
        // transaction resolves, so the warning can't linger forever.
        let previous = actionTask
        actionTask = Task {
            _ = await previous?.value
            guard gen == actionGeneration else { return }
            await body(gen)
            guard gen == actionGeneration else { return }
            // Allow a concurrent poll to finish without masking external changes indefinitely.
            let deadline = Date().addingTimeInterval(3.5)
            while gen == actionGeneration,
                  let target = optimisticSelection,
                  observer.status.map(daemonSelection) != target,
                  Date() < deadline {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard gen == actionGeneration else { return }
            optimisticSelection = nil
        }
    }

    /// The daemon commits the pin and authorized arm request together.
    private func activate(_ key: String, generation gen: Int) async {
        guard gen == actionGeneration else { return }
        let ok = await observer.activateProfile(key)
        guard gen == actionGeneration else { return }
        actionError = ok ? nil : "Could not activate this profile. Check service status."
        if !ok { optimisticSelection = nil }
    }

    @ViewBuilder
    private func fanCards(_ status: TelemetrySnapshot) -> some View {
        if status.fans.isEmpty {
            Text("Fan telemetry is not available yet.")
                .font(VentusFont.body(11))
                .foregroundStyle(VentusPalette.ink3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(VentusPalette.lift)
                }
        } else {
            HStack(spacing: 8) {
                ForEach(status.fans.prefix(2), id: \.fanIndex) { fan in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ventusFanLabel(index: fan.fanIndex).uppercased())
                            .font(VentusFont.body(10, weight: .semibold))
                            .foregroundStyle(VentusPalette.accentDeep)
                            .lineLimit(1)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(fan.measuredRPM.map { String(format: "%.0f", $0) } ?? "--")
                                .font(VentusFont.number(19, weight: .bold))
                                .foregroundStyle(VentusPalette.ink)
                            Text("rpm")
                                .font(VentusFont.body(10, weight: .medium))
                                .foregroundStyle(VentusPalette.ink3)
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(VentusPalette.lift)
                    }
                }
            }
        }
    }

    private func armControls(_ status: TelemetrySnapshot) -> some View {
        // Authorize-once model: the profile selector IS the control surface.
        // Picking Quiet/Balanced/Perf arms and drives; Auto returns to Apple.
        // The first-ever pick shows a single authorization card, then never again.
        VStack(spacing: 9) {
            if let actionError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text(actionError)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(VentusFont.body(10, weight: .medium))
                .foregroundStyle(VentusPalette.warn)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let pending = pendingProfile {
                authorizationCard(pending)
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Fan control")
                            .font(VentusFont.body(12, weight: .semibold))
                            .foregroundStyle(VentusPalette.ink)
                        Text(status.controlDescription)
                        .font(VentusFont.body(10))
                        .foregroundStyle(status.mode == "armed" ? VentusPalette.accentDeep : VentusPalette.ink3)
                    }
                    Spacer()
                    if status.mode == "armed", status.fault == nil {
                        Circle()
                            .fill(VentusPalette.accent)
                            .frame(width: 8, height: 8)
                    }
                }
            }
        }
    }

    private func authorizationCard(_ pending: String) -> some View {
        VStack(spacing: 8) {
            Text("Enable fan control?")
                .font(VentusFont.body(12, weight: .semibold))
                .foregroundStyle(VentusPalette.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Fan control stays on when you quit the app. At 95 °C or critical thermal pressure, Ventus requests maximum speed. Choose Auto to return control to macOS. Ventus retries if it cannot verify the handoff.")
                .font(VentusFont.body(11))
                .foregroundStyle(VentusPalette.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button {
                    pendingProfile = nil
                } label: {
                    Text("Not now").frame(maxWidth: .infinity)
                }
                .buttonStyle(VentusButtonStyle(kind: .ghost))
                Button {
                    controlAuthorized = true
                    pendingProfile = nil
                    optimisticSelection = pending
                    enqueueAction { gen in await activate(pending, generation: gen) }
                } label: {
                    Text("Enable").frame(maxWidth: .infinity)
                }
                .buttonStyle(VentusButtonStyle(kind: .primary))
            }
        }
        .padding(10)
        .background(VentusPalette.accentTint)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func headerMeta(_ status: TelemetrySnapshot) -> String {
        let temperature = status.temperature(for: "cpu_perf") ?? status.hottestTemperature
        let temperatureText = temperature.map { String(format: "CPU %.0f°C", $0) } ?? "CPU --°C"
        let powerText = status.packageWatts.map { String(format: "%.0f W", $0) } ?? "-- W"
        return "\(temperatureText) · \(powerText)"
    }

    private func reasonText(_ status: TelemetrySnapshot) -> String {
        if status.explanations.contains(where: { $0.winner == "safety_override" }) {
            return "Thermal override is requesting maximum speed"
        }
        if let fault = status.fault { return fault }
        if status.mode == "suspended" { return "Control paused for sleep or wake" }
        if status.mode == "monitor" { return "Monitoring only" }
        if status.mode == "recovery" { return "Fan release unverified. Retrying." }
        if status.mode == "error" { return "Fan state unavailable" }
        guard status.mode == "armed" else {
            // Don't claim Apple has the fans while the last transaction failed
            // (e.g. a disarm whose restore could not be verified).
            if actionError != nil {
                return "Fan state unverified — see the warning below"
            }
            return "Apple is managing the fans"
        }
        guard let explanation = status.explanations.first else {
            if status.activeProfile == "auto-apple" { return "Apple is managing the fans" }
            if let rule = status.activeRule, !rule.isEmpty {
                return rule
            }
            return "\(ventusProfileTitle(status.activeProfile)) profile is active"
        }

        switch explanation.winner {
        case "pressure_floor":
            return "System pressure is holding a safe fan floor"
        case "slew_limited":
            return "Fan speed is changing gradually"
        case "power_curve":
            return "Package power is leading the fan target"
        default:
            return "Temperature curve is setting the fan target"
        }
    }

    private func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        showMainWindow = true
        openWindow(id: "mainWindow")
    }
}

private struct ReasonPill: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1 / 30)) { timeline in
            let pulse = reduceMotion
                ? 1
                : 0.58 + (sin(timeline.date.timeIntervalSinceReferenceDate * 2.8) + 1) * 0.21
            HStack(spacing: 8) {
                Circle()
                    .fill(VentusPalette.accent)
                    .frame(width: 7, height: 7)
                    .opacity(pulse)
                Text(text)
                    .font(VentusFont.body(11, weight: .medium))
                    .foregroundStyle(VentusPalette.accentDeep)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(VentusPalette.accentTint)
            }
        }
    }
}
