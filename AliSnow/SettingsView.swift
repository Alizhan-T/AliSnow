import SwiftUI

struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general = "General"
        case surfaces = "Surfaces"
        case performance = "Performance"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .general: return "slider.horizontal.3"
            case .surfaces: return "square.stack.3d.up.fill"
            case .performance: return "bolt.fill"
            }
        }
    }

    @ObservedObject var settings: AppSettings
    @ObservedObject var overlayManager: SnowOverlayManager
    @State private var updateStatus = ""
    @State private var checkingForUpdates = false
    @State private var availableVersion: String?
    @State private var selectedTab: Tab = .general
    @State private var accessibilityGranted: Bool = DesktopObstacleScanner.isAccessibilityTrusted

    var body: some View {
        VStack(spacing: 0) {
            // Top Alcove-style segmented tab bar
            HStack(spacing: 6) {
                ForEach(Tab.allCases) { tab in
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                            selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 12, weight: .semibold))
                            Text(LocalizedStringKey(tab.rawValue))
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                        }
                        .foregroundStyle(selectedTab == tab ? .white : .secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            Capsule()
                                .fill(selectedTab == tab ? settings.weatherMode.accentColor.opacity(0.28) : Color.clear)
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            selectedTab == tab ? settings.weatherMode.accentColor.opacity(0.6) : Color.clear,
                                            lineWidth: 0.9
                                        )
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.\(tab.rawValue.lowercased())")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider().opacity(0.35)

            ScrollView {
                VStack(spacing: 14) {
                    switch selectedTab {
                    case .general:
                        generalSection
                    case .surfaces:
                        surfacesSection
                    case .performance:
                        performanceSection
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 470, height: 390)
        .background(.ultraThinMaterial)
        .preferredColorScheme(.dark)
        .onAppear {
            refreshSystemPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSystemPermissions()
        }
    }

    private func refreshSystemPermissions() {
        accessibilityGranted = DesktopObstacleScanner.isAccessibilityTrusted
        settings.refreshLaunchAtLoginStatus()
    }

    private var generalSection: some View {
        VStack(spacing: 12) {
            settingsCard(title: "Startup & Display") {
                HStack {
                    Button("Check for Updates") {
                        checkingForUpdates = true
                        availableVersion = nil
                        updateStatus = String(localized: "Checking…")
                        Task {
                            defer { checkingForUpdates = false }
                            do {
                                availableVersion = try await ReleaseChecker.check()
                                updateStatus = availableVersion == nil ? String(localized: "You’re up to date.") : ""
                            } catch ReleaseChecker.CheckError.rateLimited {
                                updateStatus = String(localized: "GitHub is limiting requests. Try again in an hour.")
                            } catch {
                                updateStatus = String(localized: "Couldn’t check for updates. Try again.")
                            }
                        }
                    }
                    .disabled(checkingForUpdates)
                    if let availableVersion {
                        Link("Download \(availableVersion)", destination: ReleaseChecker.releasesPage)
                    } else {
                        Text(updateStatus).font(.caption)
                    }
                }
                Toggle("Launch AliSnow at Login", isOn: $settings.launchAtLogin)
                if settings.launchAtLoginNeedsApproval {
                    HStack {
                        Text("Allow AliSnow in System Settings → Login Items to finish turning this on.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items") { settings.openLoginItemsSettings() }
                    }
                } else if let error = settings.launchAtLoginError {
                    Text("Couldn’t change the login item: \(error)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Divider().opacity(0.25)
                Toggle("Render Above All Windows", isOn: $settings.overlayAboveWindows)
                Text(
                    settings.overlayAboveWindows
                        ? String(localized: "Weather falls across your entire screen over open apps.")
                        : String(localized: "Weather stays right above your desktop wallpaper & icons, behind open windows.")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            settingsCard(title: "Eye Comfort & Interaction") {
                Toggle("Eye Comfort Mode", isOn: $settings.comfortModeEnabled)
                Toggle("Auto-Comfort (Night, Low Brightness, Reduce Motion, Low Power)", isOn: $settings.autoComfortEnabled)
                if !overlayManager.activeComfortReasons.isEmpty {
                    Text("Auto-Comfort active: \(overlayManager.activeComfortReasons.map { NSLocalizedString($0, comment: "") }.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(settings.weatherMode.accentColor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Divider().opacity(0.25)

                Toggle("Reading Focus (Fade Over Windows)", isOn: $settings.readingFocusEnabled)
                Text("Smoothly dims weather particles over open windows so code and text stay crisp and effortless to read.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Divider().opacity(0.25)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Eye Comfort Softening")
                        Spacer()
                        Text("\(Int(settings.eyeComfort * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.eyeComfort, in: 0.0...1.0)
                        .tint(settings.weatherMode.accentColor)
                        .disabled(!settings.comfortModeEnabled)
                }

                Divider().opacity(0.25)

                Toggle("Cursor Wind & Umbrella Shield", isOn: $settings.cursorInteraction)
                Text("Move your cursor to part snow, swirl petals/fireflies, shield against rain, or brush away snowdrifts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Toggle("Snowflake Follows Cursor", isOn: $settings.cursorSnowflakeEnabled)
                    .accessibilityIdentifier("cursorSnowflake")
                Text("A sparkling ice-crystal snowflake and gentle snowfall trail follow your pointer in Snow and Blizzard modes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Toggle("Seasonal Cursor", isOn: $settings.newYearCursorEnabled)
                    .accessibilityIdentifier("newYearCursor")
                Text("Adds a seasonal charm (Santa hat, mini umbrella, sakura blossom, maple leaf, moon) next to your cursor.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Toggle("Cursor Trail", isOn: $settings.cursorTrailEnabled)
                    .accessibilityIdentifier("cursorTrail")
                Text("Streams snow, raindrops, petals, leaves, or fireflies softly from your cursor.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("Reset This Weather Preset") { settings.resetCurrentPreset() }
                Button("Reset to Defaults") {
                    settings.resetDefaults()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var surfacesSection: some View {
        VStack(spacing: 12) {
            settingsCard(title: "Accumulation & Collisions") {
                Toggle("Enable Drifts, Petals & Splashes", isOn: $settings.accumulationEnabled)
                Divider().opacity(0.25)
                Toggle("Land on Open Window Tops", isOn: $settings.windowTopsEnabled)
                    .accessibilityIdentifier("landOnWindowTops")
                    .disabled(!settings.accumulationEnabled)
                Toggle("Land on Finder Desktop Folders", isOn: $settings.desktopFoldersEnabled)
                    .disabled(!settings.accumulationEnabled)
                Divider().opacity(0.25)
                Toggle("Auto Santa Snowplow (Clears Deep Drifts)", isOn: $settings.autoSantaEnabled)
                    .disabled(!settings.accumulationEnabled)
                Text("Santa drives his red snowplow across the bottom edge when drifts build up, or anytime from the Menu Bar HUD.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            settingsCard(title: "Finder Desktop Folders Access") {
                HStack(spacing: 10) {
                    Image(systemName: accessibilityGranted ? "checkmark.seal.fill" : "lock.shield.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(accessibilityGranted ? .green : .orange)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(accessibilityGranted ? String(localized: "Accessibility Permission Granted") : String(localized: "Accessibility Needed for Desktop Icons"))
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(
                            accessibilityGranted
                                ? String(localized: "AliSnow can read Finder icon positions and rest snow caps on your folders.")
                                : String(localized: "Window tops & bottom drifts already work with zero permissions. Grant Accessibility to also detect Finder desktop folders.")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                if !accessibilityGranted {
                    HStack(spacing: 8) {
                        Button("Request Permission") {
                            DesktopObstacleScanner.promptForAccessibilityPermission()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                accessibilityGranted = DesktopObstacleScanner.isAccessibilityTrusted
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(settings.weatherMode.accentColor)
                        .controlSize(.small)

                        Button("Open System Settings") {
                            DesktopObstacleScanner.openAccessibilitySettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("Refresh") {
                            accessibilityGranted = DesktopObstacleScanner.isAccessibilityTrusted
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
            }

            HStack {
                Text("Currently tracking \(overlayManager.trackedObstacleCount) surface ledges.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Send Santa") {
                    overlayManager.summonSanta()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!settings.weatherMode.supportsSantaPlow)
                Button("Sweep All") {
                    overlayManager.clearAccumulation()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var performanceSection: some View {
        VStack(spacing: 12) {
            settingsCard(title: "Frame Rate & Energy") {
                HStack {
                    Text("Target Frame Rate")
                    Spacer()
                    Picker("Target Frame Rate", selection: $settings.targetFPS) {
                        Text("30 FPS (Eco)").tag(30)
                        Text("60 FPS").tag(60)
                        Text("120 FPS").tag(120)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                }

                Divider().opacity(0.25)

                Toggle("Auto-throttle to 30 FPS in Low Power Mode", isOn: $settings.autoThrottleLowPower)

                Toggle("Adaptive Frame Rate", isOn: $settings.adaptiveFrameRateEnabled)
                    .accessibilityIdentifier("adaptiveFrameRate")
                Text("Lowers the frame rate to save CPU while the cursor and windows are still.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            settingsCard(title: "Live GPU Telemetry") {
                if let errorMessage = overlayManager.rendererErrorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(0.18))
                    )
                }

                HStack(spacing: 12) {
                    telemetryTile(
                        label: "Particles",
                        value: "\(overlayManager.activeParticleCount)",
                        icon: "sparkles"
                    )
                    telemetryTile(
                        label: "Surfaces",
                        value: "\(overlayManager.trackedObstacleCount)",
                        icon: "macwindow"
                    )
                    telemetryTile(
                        label: "State",
                        value: overlayManager.rendererErrorMessage != nil
                            ? String(localized: "Error")
                            : (settings.isActive ? String(localized: "Metal GPU") : String(localized: "Paused")),
                        icon: overlayManager.rendererErrorMessage != nil ? "exclamationmark.triangle" : "cpu"
                    )
                }

                Text("Shader library: \(overlayManager.shaderSourceLabel)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func telemetryTile(label: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(LocalizedStringKey(label), systemImage: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(0.05))
        )
    }

    private func settingsCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(LocalizedStringKey(title))
                .textCase(.uppercase)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .tracking(0.7)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.7)
                    )
            )
        }
    }
}
