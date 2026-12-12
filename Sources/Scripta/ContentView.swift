import AppKit
import AVFoundation
import ScriptaCore
import Speech
import SwiftUI

// MARK: - Color Theme

private enum Theme {
    static let bg = Color(red: 0.071, green: 0.075, blue: 0.090)
    static let surface = Color(red: 0.118, green: 0.122, blue: 0.137)
    static let surfaceHigh = Color(red: 0.180, green: 0.185, blue: 0.205)
    static let border = Color.white.opacity(0.10)
    static let borderLight = Color.white.opacity(0.15)
    static let accent = Color(red: 0.35, green: 0.60, blue: 1.0)
    static let accentSoft = Color(red: 0.72, green: 0.82, blue: 1.0)
    static let textPrimary = Color(red: 0.94, green: 0.94, blue: 0.96)
    static let textSecondary = Color(red: 0.65, green: 0.67, blue: 0.72)
    static let textMuted = Color(red: 0.48, green: 0.50, blue: 0.55)
    static let red = Color(red: 0.576, green: 0.0, blue: 0.039)
    static let redBright = Color(red: 1.0, green: 0.706, blue: 0.671)
}

// MARK: - Display Mode

enum DisplayMode: String {
    case full
    case minimal
}

extension Notification.Name {
    static let displayModeChanged = Notification.Name("Scripta.displayModeChanged")
    static let showMeetingHistory = Notification.Name("Scripta.showMeetingHistory")
    static let showScheduledRecordings = Notification.Name("Scripta.showScheduledRecordings")
    static let minimalWindowLayoutNeeded = Notification.Name("Scripta.minimalWindowLayoutNeeded")
}

// MARK: - Main View

struct ContentView: View {
    @ObservedObject var recorder: MeetingRecorder
    @ObservedObject var summaryModelManager: SummaryModelManager
    @ObservedObject var translationService: TranslationService
    @ObservedObject var meetingStore: MeetingStore
    @ObservedObject var scheduleCoordinator: ScheduleCoordinator
    var onOpenModelSettings: (() -> Void)?

    @StateObject private var summaryService = SummaryService()
    @StateObject private var suggestionCoordinator = SuggestionCoordinator()
    @State private var hasMicPermission = false
    @State private var now = Date()
    @State private var showSummary = false
    @State private var showChatPanel = false
    @State private var showHistoryPanel = false
    @State private var showSchedulePanel = false
    @AppStorage("Scripta.displayMode") private var displayMode: String = DisplayMode.full.rawValue
    @AppStorage("Scripta.fontScale") private var fontScale: Double = 1.0
    @AppStorage("Scripta.suggestionsEnabled") private var suggestionsEnabled = true
    @AppStorage("Scripta.showPostInstallMicHint") private var showPostInstallMicHint = false
    @AppStorage("Scripta.recordingDisclaimerAccepted") private var disclaimerAccepted = false
    @AppStorage(MeetingRecorder.preventSleepWhileRecordingKey) private var preventSleepWhileRecording = true
    @State private var showRecordingDisclaimer = false
    @State private var chatPendingQuestion: String?
    @State private var rollingContextText = ""
    @State private var whisperModelState: WhisperModelState = WhisperEngine.isModelDownloaded ? .ready : .missing
    @State private var whisperDownloadProgress: String = ""
    /// When false during capture, live captions show a short rolling window only.
    @State private var showFullLiveCaptions = false

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private let liveCaptionWindowSeconds: TimeInterval = 45
    private let liveCaptionMinLines = 6
    /// Stable committed lines shown in minimal mode (partial is pinned separately).
    private let minimalStableCaptionLines = 3

    enum WhisperModelState { case missing, downloading, ready, failed }

    private var isMinimal: Bool { displayMode == DisplayMode.minimal.rawValue }

    private var isLiveCaptionsMode: Bool {
        recorder.isRecording || recorder.state == .transcribing
    }

    /// Short-window captions for live UI; expand with `showFullLiveCaptions`.
    private var visibleLiveCaptionEntries: [TranscriptEntry] {
        let all = recorder.entries
        guard !all.isEmpty else { return [] }
        if showFullLiveCaptions || !isLiveCaptionsMode {
            return all
        }

        let cutoff = now.addingTimeInterval(-liveCaptionWindowSeconds)
        let recentByTime = all.filter { $0.timestamp >= cutoff }
        if recentByTime.count >= liveCaptionMinLines {
            return recentByTime
        }
        return Array(all.suffix(liveCaptionMinLines))
    }

    private var liveTranscriptText: String {
        recorder.entries.map { "[\($0.speaker)] \($0.text)" }.joined(separator: "\n")
    }

    private var committedEntrySignature: String {
        recorder.entries
            .filter(\.isCommitted)
            .map { "\($0.id.uuidString):\($0.text.count)" }
            .joined(separator: "|")
    }

    /// Tracks live (uncommitted) tail text so we can translate partial lines without a 1s timer.
    private var liveTranslationSignature: String {
        guard let last = recorder.entries.last, !last.isCommitted else { return "" }
        return "\(last.id.uuidString):\(last.text.count)"
    }

    private let fontScaleMin: Double = 0.7
    private let fontScaleMax: Double = 1.8
    private let fontScaleStep: Double = 0.1

    private func scaled(_ baseSize: CGFloat) -> CGFloat {
        baseSize * CGFloat(fontScale)
    }

    private func requestStartRecording() {
        if disclaimerAccepted {
            Task { @MainActor in await recorder.startRecording() }
        } else {
            showRecordingDisclaimer = true
        }
    }

    var body: some View {
        rootWithAlerts
    }

    @ViewBuilder
    private var modeRoot: some View {
        if isMinimal {
            minimalBody
        } else {
            fullBody
        }
    }

    private var rootWithLifecycle: some View {
        rootWithLifecycleTranslation
            .onReceive(NotificationCenter.default.publisher(for: .showMeetingHistory)) { _ in
                showHistoryPanel = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .showScheduledRecordings)) { _ in
                showSchedulePanel = true
            }
            .modifier(TranslationTaskModifier(translationService: translationService))
    }

    private var rootWithLifecycleTranslation: some View {
        rootWithLifecycleCore
            .onChange(of: translationService.isSessionReady) { _, ready in
                if ready { translateCommittedEntries() }
            }
            .onChange(of: translationService.isEnabled) { _, enabled in
                if enabled {
                    translateCommittedEntries()
                } else {
                    translationService.clearSession()
                }
            }
            .onChange(of: recorder.recognitionLanguage) { _, code in
                translationService.syncSourceLanguage(withMeetingLanguage: code)
                checkLanguageAvailability()
                checkWhisperLanguageSupport()
            }
            .onChange(of: translationService.targetLanguageCode) { _, _ in
                invalidateTranslationCache()
                translateCommittedEntries()
            }
            .onChange(of: translationService.sourceLanguageCode) { _, _ in
                invalidateTranslationCache()
                translateCommittedEntries()
            }
    }

    private var rootWithLifecycleCore: some View {
        modeRoot
            .preferredColorScheme(.dark)
            .onChange(of: recorder.entries.count) { _, _ in
                translateCommittedEntries()
                updateSuggestionContext()
                syncMinimalWindowLayoutIfNeeded()
            }
            .onChange(of: committedEntrySignature) { _, _ in
                updateSuggestionContext()
                translateCommittedEntries()
                syncMinimalWindowLayoutIfNeeded()
            }
            .onChange(of: liveTranslationSignature) { _, _ in
                translateCommittedEntries()
                syncMinimalWindowLayoutIfNeeded()
            }
            .onChange(of: recorder.state) {
                handleRecorderStateChange()
            }
            .onChange(of: fontScale) { _, _ in
                handleFontScaleChange()
            }
            .onChange(of: showChatPanel) { _, _ in
                requestFullWindowLayout(animated: true, widthOnly: true)
            }
            .onChange(of: canOpenArchiveChat) { _, allowed in
                if !allowed, !recorder.isRecording, showChatPanel {
                    showChatPanel = false
                }
            }
            .onChange(of: suggestionsEnabled) { _, enabled in
                if !enabled { suggestionCoordinator.reset() }
            }
            .onChange(of: showSummary) { _, _ in
                if !isMinimal {
                    requestFullWindowLayout(animated: false)
                }
            }
            .task { await summaryModelManager.checkConnection() }
            .onAppear { handleAppear() }
            .onReceive(NotificationCenter.default.publisher(for: .displayModeChanged)) { note in
                guard let mode = note.object as? DisplayMode else { return }
                if displayMode != mode.rawValue {
                    displayMode = mode.rawValue
                }
                if mode == .minimal {
                    DispatchQueue.main.async { syncMinimalWindowLayoutIfNeeded() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshPermissionStatus()
                syncMinimalWindowLayoutIfNeeded()
            }
            .onReceive(timer) { now = $0; updateSuggestionContext() }
    }

    private var rootWithAlerts: some View {
        rootWithLifecycle
            .modifier(RecordingDisclaimerAlertModifier(
                isPresented: $showRecordingDisclaimer,
                onAccept: {
                    disclaimerAccepted = true
                    Task { @MainActor in await recorder.startRecording() }
                }
            ))
            .onChange(of: suggestionCoordinator.currentSuggestion?.question) { _, _ in
                if isMinimal { requestMinimalWindowLayout() }
            }
            .onChange(of: preventSleepWhileRecording) { _, _ in
                recorder.syncSleepAssertionWithPreference()
            }
            .modifier(ScheduledRecordingConflictAlertModifier(coordinator: scheduleCoordinator))
    }

    private func handleRecorderStateChange() {
        if recorder.state == .recording {
            resetSummaryUI()
            showFullLiveCaptions = false
        }
        if recorder.canSummarize && summaryModelManager.isReady && !recorder.suppressAutoSummary {
            showSummary = true
        }
        if recorder.state != .recording {
            suggestionCoordinator.reset()
        }
        if isMinimal {
            syncMinimalWindowLayoutIfNeeded()
        } else {
            requestFullWindowLayout(animated: true)
        }
    }

    private func handleFontScaleChange() {
        if isMinimal {
            requestMinimalWindowLayout()
        } else {
            requestFullWindowLayout(animated: true)
        }
    }

    private func handleAppear() {
        refreshPermissionStatus()
        suggestionCoordinator.logAvailabilityIfNeeded()
        translationService.syncSourceLanguage(withMeetingLanguage: recorder.recognitionLanguage)
        checkWhisperLanguageSupport()
        translationService.onTranslated = { entryID, source, translated in
            applyTranslation(entryID: entryID, source: source, translated: translated)
        }
        if isMinimal {
            requestMinimalWindowLayout()
        } else {
            requestFullWindowLayout(animated: false)
        }
    }

    private var suggestionsActive: Bool {
        suggestionsEnabled && suggestionCoordinator.isPlatformAvailable
    }

    @ViewBuilder
    private var suggestionStripIfNeeded: some View {
        if suggestionsActive, let suggestion = suggestionCoordinator.currentSuggestion {
            SuggestionStrip(
                suggestion: suggestion,
                onDeepAsk: { openAskAI(with: suggestion.question) },
                onDismiss: { suggestionCoordinator.dismissCurrent() }
            )
        }
    }

    /// Live captions only while recording; after stop, Chat uses Final Whisper text only.
    private var chatTranscriptText: String {
        if recorder.isRecording {
            if !rollingContextText.isEmpty { return rollingContextText }
            return liveTranscriptText
        }
        if recorder.isBusyAfterStop {
            return ""
        }
        let finalText = recorder.finalTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        if recorder.transcriptStatus == .final, !finalText.isEmpty {
            return finalText
        }
        if recorder.transcriptStatus == .final, !recorder.exportedFilePath.isEmpty {
            let url = URL(fileURLWithPath: recorder.exportedFilePath).appendingPathComponent("transcript.md")
            if let disk = try? String(contentsOf: url, encoding: .utf8) {
                let trimmed = disk.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return ""
    }

    private var canOpenArchiveChat: Bool {
        if recorder.isRecording { return true }
        if recorder.isBusyAfterStop { return false }
        return recorder.canSummarize
    }

    private var chatPanelHelp: String {
        if showChatPanel { return "Hide chat panel" }
        if recorder.isRecording { return "Open chat panel (live context)" }
        if recorder.isBusyAfterStop { return "Waiting for final Whisper transcript" }
        if recorder.transcriptStatus == .finalFailed {
            return "Final transcript failed — Retry Final first"
        }
        if canOpenArchiveChat { return "Open chat panel (final transcript)" }
        return "Chat needs a final Whisper transcript"
    }

    private func openAskAI(with question: String) {
        guard canOpenArchiveChat else { return }
        if isMinimal {
            switchToMode(.full)
        }
        showChatPanel = true
        requestFullWindowLayout(animated: true, widthOnly: true)
        suggestionCoordinator.dismissCurrent()

        // ChatPanel is created after showChatPanel flips; defer so onChange/onAppear can consume it.
        chatPendingQuestion = nil
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        DispatchQueue.main.async {
            chatPendingQuestion = trimmed
        }
    }

    private func requestFullWindowLayout(animated: Bool = false, widthOnly: Bool = false) {
        NotificationCenter.default.post(
            name: .fullWindowLayoutNeeded,
            object: nil,
            userInfo: [
                WindowLayoutUserInfoKey.showChatPanel: showChatPanel,
                WindowLayoutUserInfoKey.fontScale: fontScale,
                WindowLayoutUserInfoKey.animated: animated,
                WindowLayoutUserInfoKey.widthOnly: widthOnly,
            ]
        )
    }

    // MARK: - Full Mode Body

    private var fullBody: some View {
        HSplitView {
            VStack(spacing: 0) {
                topBar
                Divider().background(Theme.border)

                VStack(spacing: 0) {
                    if !hasMicPermission && recorder.state == .idle {
                        permissionBanner.padding(.horizontal, 20).padding(.top, 16)
                    }
                    if !summaryModelManager.isReady && recorder.state == .idle {
                        aiModelBanner.padding(.horizontal, 20).padding(.top, 16)
                    }
                    if whisperModelState != .ready && recorder.state == .idle {
                        whisperModelBanner.padding(.horizontal, 20).padding(.top, 16)
                    }
                    statusStrip.padding(.horizontal, 20).padding(.top, 16)
                }

                transcriptPanel
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                if showSummary || summaryService.isGenerating || !summaryService.streamingText.isEmpty {
                    summaryPanel.padding(.horizontal, 20).padding(.top, 8)
                }

                exportStrip.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 8)
                suggestionStripIfNeeded
                    .padding(.horizontal, 20)
                bottomBar
            }
            .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.bg)

            if showChatPanel {
                ChatPanel(
                    transcriptText: chatTranscriptText,
                    modelName: summaryModelManager.selectedModel,
                    isModelReady: summaryModelManager.isReady,
                    outputLanguageInstruction: MeetingLanguage.outputLanguageInstruction(for: recorder.recognitionLanguage),
                    pendingQuestion: $chatPendingQuestion
                )
                .frame(minWidth: 320, idealWidth: 380, maxWidth: 480)
                .layoutPriority(1)
            }
        }
        .sheet(isPresented: $showHistoryPanel) {
            HistoryPanel(
                store: meetingStore,
                modelName: summaryModelManager.selectedModel,
                isModelReady: summaryModelManager.isReady,
                onDismiss: { showHistoryPanel = false }
            )
            .frame(minWidth: 600, minHeight: 500)
        }
        .sheet(isPresented: $showSchedulePanel) {
            SchedulePanel(
                coordinator: scheduleCoordinator,
                onDismiss: { showSchedulePanel = false }
            )
        }
    }

    // MARK: - Minimal Mode Body (Live Captions Style)

    private var lastEntryText: String {
        recorder.entries.last?.text ?? ""
    }

    private var minimalBody: some View {
        VStack(spacing: 0) {
            minimalDragStrip
            minimalCaptionArea
            suggestionStripIfNeeded
            minimalControlBar
        }
        .frame(
            minWidth: WindowLayout.minimalContentWidth(fontScale: fontScale),
            maxWidth: WindowLayout.minimalMaxSize(fontScale: fontScale).width,
            minHeight: WindowLayout.minimalMinContentHeight(fontScale: fontScale),
            alignment: .top
        )
        .background(Color.black.opacity(0.82))
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        .onAppear { requestMinimalWindowLayout() }
    }

    private var minimalDragStrip: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color.white.opacity(0.2))
                .frame(width: 4, height: 4)
            Circle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 4, height: 4)
            Circle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 4, height: 4)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .help("Drag to move")
    }

    private func requestMinimalWindowLayout() {
        NotificationCenter.default.post(name: .minimalWindowLayoutNeeded, object: nil)
    }

    /// Committed-only stack for minimal; keeps the floating bar readable.
    private var minimalStableCaptionEntries: [TranscriptEntry] {
        let committed = recorder.entries.filter(\.isCommitted)
        return Array(committed.suffix(minimalStableCaptionLines))
    }

    /// At most one live draft line, pinned under the stable stack.
    private var minimalPartialCaptionEntry: TranscriptEntry? {
        guard let last = recorder.entries.last, !last.isCommitted else { return nil }
        return last
    }

    private var minimalCaptionArea: some View {
        let stable = minimalStableCaptionEntries
        let partial = minimalPartialCaptionEntry
        return VStack(alignment: .leading, spacing: 4) {
            if stable.isEmpty && partial == nil {
                Text(recorder.isRecording ? "Listening…" : "Press ● to start")
                    .font(.system(size: scaled(15), weight: .medium))
                    .foregroundStyle(Theme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(stable.enumerated()), id: \.element.id) { idx, entry in
                    minimalEntryRow(
                        entry,
                        isLatest: partial == nil && idx == stable.count - 1,
                        isPartial: false
                    )
                }
                if let partial {
                    minimalEntryRow(partial, isLatest: true, isPartial: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        if let last = recorder.entries.last {
            withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(last.id, anchor: .bottom) }
        }
    }

    private func minimalEntryRow(_ entry: TranscriptEntry, isLatest: Bool, isPartial: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(speakerColor(entry.speaker).opacity(isPartial ? 0.55 : 1.0))
                .frame(width: 6, height: 6)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.text)
                    .font(.system(size: scaled(15), weight: isPartial ? .regular : .medium))
                    .foregroundStyle(
                        isPartial
                            ? Color.white.opacity(0.62)
                            : (isLatest ? .white : Color.white.opacity(0.88))
                    )
                    .lineSpacing(scaled(2))
                    // Minimal: no italic — partial is only slightly dimmer so the bar stays readable.

                if let translated = entry.translatedText, shouldShowTranslation, !isPartial {
                    Text(translated)
                        .font(.system(size: scaled(14)))
                        .foregroundStyle(Theme.textSecondary.opacity(0.85))
                }
            }
        }
        .padding(.vertical, 3)
        .opacity(isPartial ? 0.9 : 1.0)
    }

    private var minimalControlBar: some View {
        HStack(spacing: 8) {
            if recorder.isRecording {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                        .modifier(PulseAnimation())
                    Text(formattedDuration)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.red.opacity(0.9))
                }
                .fixedSize()
            }

            fontSizeControlsCompact

            Spacer(minLength: 8)

            if recorder.isRecording {
                Button {
                    recorder.stopRecording()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Color.red.opacity(0.8), in: Circle())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    requestStartRecording()
                } label: {
                    Image(systemName: "record.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(recorder.isBusyAfterStop)
            }

            Button {
                switchToMode(.full)
            } label: {
                Image(systemName: "rectangle.expand.vertical")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Switch to full view")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color.black.opacity(0.3))
    }

    private func syncMinimalWindowLayoutIfNeeded() {
        guard isMinimal else { return }
        requestMinimalWindowLayout()
    }

    private func refreshPermissionStatus() {
        let authorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        hasMicPermission = authorized
        if authorized {
            showPostInstallMicHint = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let again = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            hasMicPermission = again
            if again {
                showPostInstallMicHint = false
            }
        }
    }

    private func switchToMode(_ mode: DisplayMode) {
        displayMode = mode.rawValue
        NotificationCenter.default.post(name: .displayModeChanged, object: mode)
    }

    private func increaseFontScale() {
        fontScale = min(fontScaleMax, fontScale + fontScaleStep)
    }

    private func decreaseFontScale() {
        fontScale = max(fontScaleMin, fontScale - fontScaleStep)
    }

    private func resetFontScale() {
        fontScale = 1.0
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 0) {
            Text("Scripta")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
            if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                Text("v\(version)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.textMuted)
                    .padding(.leading, 4)
            }

            Divider().frame(height: 14).padding(.horizontal, 12)

            if recorder.isRecording {
                recordingBadge
            } else if recorder.state == .finalizing {
                Text("Final transcript")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accentSoft)
                    .textCase(.uppercase)
                    .tracking(1)
            } else if recorder.transcriptStatus == .finalFailed {
                Text("Final failed")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.redBright)
                    .textCase(.uppercase)
                    .tracking(1)
            } else {
                Text(recorder.state.rawValue)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .textCase(.uppercase)
                    .tracking(1)
            }

            Spacer()

            if !recorder.exportedFilePath.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                    Text(recorder.exportedFilePath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.textMuted)
                .frame(maxWidth: 280)
                .padding(.trailing, 8)
            }

            TopBarIconButton(
                systemName: "calendar.badge.clock",
                help: "Scheduled recordings"
            ) {
                showSchedulePanel = true
            }
            .padding(.trailing, 2)

            TopBarIconButton(
                systemName: "clock.arrow.circlepath",
                help: "Meeting history"
            ) {
                showHistoryPanel = true
            }
            .padding(.trailing, 2)

            TopBarIconButton(
                systemName: showChatPanel ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right",
                isActive: showChatPanel,
                help: chatPanelHelp
            ) {
                guard canOpenArchiveChat || showChatPanel else { return }
                showChatPanel.toggle()
            }
            .opacity(canOpenArchiveChat || showChatPanel ? 1 : 0.4)
            .padding(.trailing, 2)

            fontSizeControls
                .padding(.trailing, 4)

            TopBarIconButton(
                systemName: "rectangle.compress.vertical",
                help: "Switch to minimal captions view"
            ) {
                switchToMode(.minimal)
            }
            .padding(.trailing, 4)

            aiModelBadge
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(Color.black.opacity(0.3))
    }

    private var recordingBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Theme.accent)
                .frame(width: 7, height: 7)
                .shadow(color: Theme.accent.opacity(0.6), radius: 4)
                .modifier(PulseAnimation())
            Text("LIVE RECORDING")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.5)
                .foregroundStyle(Theme.accentSoft)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Theme.accent.opacity(0.12), in: Capsule())
        .overlay(Capsule().stroke(Theme.accent.opacity(0.2), lineWidth: 0.5))
    }

    private var aiModelBadge: some View {
        Button {
            onOpenModelSettings?()
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(ollamaBadgeColor)
                    .frame(width: 6, height: 6)
                Text(ollamaBadgeLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(ollamaBadgeColor.opacity(0.9))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                summaryModelManager.isReady
                    ? Color.white.opacity(0.04)
                    : ollamaBadgeColor.opacity(0.1),
                in: Capsule()
            )
            .overlay(
                summaryModelManager.isReady
                    ? nil
                    : Capsule().stroke(ollamaBadgeColor.opacity(0.2), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var ollamaBadgeColor: Color {
        switch summaryModelManager.connectionState {
        case .ready: return .green
        case .connected, .pulling: return .orange
        default: return .red
        }
    }

    private var ollamaBadgeLabel: String {
        switch summaryModelManager.connectionState {
        case .ready: return "AI Ready"
        case .connected: return "No Model"
        case .pulling: return "Pulling..."
        case .connecting: return "Connecting..."
        default: return "Ollama Offline"
        }
    }

    // MARK: - Status Strip

    private var statusStrip: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                if !recorder.lastError.isEmpty {
                    Text(recorder.lastError)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.redBright)
                        .lineLimit(2)
                }
                Text(recorder.statusMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 1) {
                Text("DURATION")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(1.5)
                    .foregroundStyle(Theme.textMuted)
                Text(formattedDuration)
                    .font(.system(size: 32, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
            }
        }
    }

    private var formattedDuration: String {
        guard let start = recorder.recordingStartedAt else { return "00:00:00" }
        let ref = recorder.isRecording ? now : (recorder.recordingStartedAt ?? now)
        let elapsed = max(0, ref.timeIntervalSince(start))
        let h = Int(elapsed) / 3600
        let m = (Int(elapsed) % 3600) / 60
        let s = Int(elapsed) % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    // MARK: - Permission Banner

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 14))
                Text("Microphone permission required.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.orange.opacity(0.9))
                Spacer()
                Button("Recheck") {
                    refreshPermissionStatus()
                }
                .font(.system(size: 11, weight: .semibold))
                .controlSize(.small)
                Button("Open Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .controlSize(.small)
            }

            if showPostInstallMicHint {
                Text(
                    "After updating, toggle Microphone off and on for Scripta in System Settings, "
                        + "or use Scripta → Permissions Setup."
                )
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.15), lineWidth: 0.5))
    }

    // MARK: - AI Model Banner

    private var aiModelBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles")
                .foregroundStyle(Theme.accent)
                .font(.system(size: 18))

            VStack(alignment: .leading, spacing: 2) {
                Text(summaryModelManager.isConnected ? "No AI model selected" : "Ollama not connected")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(summaryModelManager.isConnected
                     ? "Select or pull an AI model to get meeting summaries after recording."
                     : "Install and start Ollama to enable local AI summaries.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
            }

            Spacer()

            Button(summaryModelManager.isConnected ? "Select Model" : "Setup Ollama") {
                onOpenModelSettings?()
            }
            .font(.system(size: 12, weight: .semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.accent.opacity(0.12), lineWidth: 0.5))
    }

    // MARK: - Whisper Model Banner

    private var whisperModelBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.mic")
                .foregroundStyle(.orange)
                .font(.system(size: 18))

            VStack(alignment: .leading, spacing: 2) {
                switch whisperModelState {
                case .missing:
                    Text("Whisper speech model required")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("Download ggml-base.bin (~142 MB) for local mic transcription via whisper.cpp.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                case .downloading:
                    Text("Downloading Whisper model...")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(whisperDownloadProgress)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                case .failed:
                    Text("Download failed")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.redBright)
                    Text("Check your internet connection and try again.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                case .ready:
                    EmptyView()
                }
            }

            Spacer()

            if whisperModelState == .missing || whisperModelState == .failed {
                Button("Download") { downloadWhisperModel() }
                    .font(.system(size: 12, weight: .semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            if whisperModelState == .downloading {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.12), lineWidth: 0.5))
    }

    private func downloadWhisperModel() {
        whisperModelState = .downloading
        whisperDownloadProgress = "Starting download..."

        Task.detached(priority: .userInitiated) {
            let modelDir = WhisperEngine.modelDirectory
            try? FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
            let destURL = WhisperEngine.defaultModelPath
            let srcURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(WhisperEngine.defaultModelName)")!

            let (tempURL, response) = try await URLSession.shared.download(from: srcURL, delegate: nil)

            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                await MainActor.run {
                    whisperModelState = .failed
                    whisperDownloadProgress = "Server returned error."
                }
                return
            }

            try? FileManager.default.removeItem(at: destURL)
            try FileManager.default.moveItem(at: tempURL, to: destURL)

            await MainActor.run {
                whisperModelState = .ready
                whisperDownloadProgress = ""
                _ = recorder.whisperEngine.loadModel()
                checkWhisperLanguageSupport()
            }
        }
    }

    // MARK: - Transcript Panel

    private var transcriptPanel: some View {
        let visible = visibleLiveCaptionEntries
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isLiveCaptionsMode ? "Live captions" : "Live captions (session)")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(
                        isLiveCaptionsMode && !showFullLiveCaptions
                            ? "Recent \(Int(liveCaptionWindowSeconds))s · partial line is temporary"
                            : "On-device preview · final transcript runs after stop"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textMuted)
                }
                Spacer()
                if isLiveCaptionsMode || showFullLiveCaptions {
                    Button {
                        showFullLiveCaptions.toggle()
                    } label: {
                        Text(showFullLiveCaptions ? "Short window" : "Show all")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.accentSoft)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(showFullLiveCaptions
                          ? "Show only the recent caption window"
                          : "Expand all live captions for this session")
                }
                Text("\(visible.count)/\(recorder.entries.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textMuted)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider().background(Theme.border)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if visible.isEmpty {
                            emptyTranscriptView
                        }
                        ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
                            entryRow(
                                entry,
                                isLast: index == visible.count - 1,
                                isPartial: !entry.isCommitted
                            )
                            .id(entry.id)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .onChange(of: recorder.entries.count) {
                    scrollToBottom(proxy)
                }
                .onChange(of: lastEntryText) {
                    scrollToBottom(proxy)
                }
                .onChange(of: showFullLiveCaptions) {
                    scrollToBottom(proxy)
                }
            }
        }
        .background(Theme.surface.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 0.5))
    }

    private var emptyTranscriptView: some View {
        VStack(spacing: 8) {
            Image(systemName: "captions.bubble")
                .font(.system(size: 28))
                .foregroundStyle(Theme.textMuted)
            Text("Live captions will appear here")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textMuted)
            Text("Final transcript is generated after you stop")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textMuted.opacity(0.8))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    private func entryRow(_ entry: TranscriptEntry, isLast: Bool, isPartial: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(speakerColor(entry.speaker))
                .frame(width: 8, height: 8)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(entry.speaker)
                        .font(.system(size: scaled(11), weight: .semibold))
                        .foregroundStyle(speakerColor(entry.speaker))
                    if isPartial {
                        Text("partial")
                            .font(.system(size: scaled(10), weight: .medium))
                            .foregroundStyle(Theme.textMuted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.06), in: Capsule())
                    }
                    Spacer(minLength: 0)
                    Text(timeString(entry.timestamp))
                        .font(.system(size: scaled(10), weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.textMuted.opacity(0.8))
                }

                Text(entry.text)
                    .font(.system(size: scaled(14), weight: isPartial ? .regular : .medium))
                    .foregroundStyle(
                        isPartial
                            ? Theme.textSecondary
                            : (isLast ? .white : Theme.textPrimary)
                    )
                    .italic(isPartial)
                    .textSelection(.enabled)
                    .lineSpacing(scaled(3))

                if let translated = entry.translatedText, shouldShowTranslation, !isPartial {
                    Text(translated)
                        .font(.system(size: scaled(14)))
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                        .lineSpacing(scaled(2))
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, scaled(10))
        .background(
            isPartial
                ? Color.white.opacity(0.03)
                : (isLast && recorder.isRecording ? Theme.accent.opacity(0.04) : .clear)
        )
        .overlay(alignment: .bottom) {
            if !isLast { Divider().background(Theme.border).padding(.leading, scaled(28)) }
        }
    }

    private func timeString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: date)
    }

    // MARK: - Summary Panel

    private var summaryPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "sparkles")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.accent)
                Text("AI Summary")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)

                if summaryService.isGenerating {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.leading, 4)
                }

                Spacer()

                if !summaryService.streamingText.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(summaryService.streamingText, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textMuted)
                    .help("Copy summary")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().background(Theme.border)

            if !summaryService.lastError.isEmpty {
                Text(summaryService.lastError)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.redBright)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }

            if summaryService.streamingText.isEmpty && !summaryService.isGenerating {
                Text("Summary will appear after recording completes.")
                    .font(.system(size: scaled(12)))
                    .foregroundStyle(Theme.textMuted)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    Text(summaryService.streamingText)
                        .font(.system(size: scaled(13)))
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .lineSpacing(scaled(4))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }
                .frame(maxHeight: 200)
            }
        }
        .background(Theme.surface.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.accent.opacity(0.15), lineWidth: 0.5))
    }

    // MARK: - Export Strip

    private var exportStrip: some View {
        HStack(spacing: 8) {
            if recorder.state == .completed, !recorder.exportedFilePath.isEmpty {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.system(size: 13))
                Text("Saved")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.green.opacity(0.8))

                Text(recorder.exportedFilePath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Button {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: recorder.exportedFilePath)
                } label: {
                    Label("Open in Finder", systemImage: "folder")
                        .font(.system(size: 11, weight: .medium))
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            } else {
                Spacer()
            }
        }
        .frame(height: 28)
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        ViewThatFits(in: .horizontal) {
            bottomBarSingleRow
            bottomBarTwoRows
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background {
            Theme.surface.opacity(0.8)
                .background(.ultraThinMaterial)
                .overlay(alignment: .top) { Divider().background(Theme.borderLight) }
        }
    }

    private var bottomBarSingleRow: some View {
        HStack(spacing: 10) {
            bottomBarLeadingControls
            Spacer(minLength: 8)
            bottomBarTrailingControls
        }
    }

    private var bottomBarTwoRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            bottomBarLeadingControls
            HStack {
                Spacer(minLength: 0)
                bottomBarTrailingControls
            }
        }
    }

    private var bottomBarLeadingControls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                micMuteButton
                saveAudioButton
                keepAwakeButton
            }
            languagePicker
            translationControls
            suggestionControls
        }
    }

    private var bottomBarTrailingControls: some View {
        HStack(spacing: 8) {
            if recorder.canRetryFinalTranscription {
                retryFinalButton
            }
            if recorder.canSummarize {
                summaryButton
            }
            echoCancellationControl
            if recorder.isRecording {
                stopButton
            } else {
                startButton
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var echoCancellationControl: some View {
        Menu {
            ForEach(EchoCancellationMode.allCases) { mode in
                Button {
                    recorder.echoCancellationMode = mode
                } label: {
                    HStack {
                        Text("Echo cancellation: \(mode.rawValue)")
                        if recorder.echoCancellationMode == mode {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 11))
                Text("Echo \(recorder.echoCancellationMode.rawValue)")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.10), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(recorder.isRecording || recorder.isBusyAfterStop)
        .help(recorder.echoCancellationMode.helpText)
    }

    private var retryFinalButton: some View {
        Button {
            recorder.retryFinalTranscription()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12))
                Text("Retry Final")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Theme.accentSoft)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Theme.accent.opacity(0.15), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Re-run local Whisper final transcription from saved audio")
    }

    private var summaryButton: some View {
        Button {
            generateSummary()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12))
                Text(summaryService.isGenerating ? "Generating..." : "Summarize")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(summaryModelManager.isReady ? Theme.accentSoft : Theme.textMuted)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Theme.accent.opacity(summaryModelManager.isReady ? 0.15 : 0.05), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!summaryModelManager.isReady || summaryService.isGenerating || !recorder.canSummarize)
        .help(
            recorder.canSummarize
                ? (summaryModelManager.isReady ? "Generate AI summary from final transcript" : "Connect Ollama and select a model first")
                : "Waiting for final Whisper transcript"
        )
        .accessibilityIdentifier("SummarizeButton")
    }

    private var startButton: some View {
        Button {
            requestStartRecording()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "record.circle")
                    .font(.system(size: 14, weight: .semibold))
                Text("Start Recording")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Theme.accent, in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(recorder.isBusyAfterStop)
        .opacity(recorder.isBusyAfterStop ? 0.4 : 1)
        .accessibilityIdentifier("RecordButton")
    }

    private var stopButton: some View {
        Button {
            recorder.stopRecording()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10))
                Text("Stop Recording")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Color(red: 0.75, green: 0.15, blue: 0.15), in: Capsule())
            .shadow(color: Color.red.opacity(0.3), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityIdentifier("StopButton")
    }

    @State private var languageModelMissing = false
    @State private var whisperLanguageUnsupported = false

    private var languagePicker: some View {
        Menu {
            ForEach(MeetingRecorder.supportedRecognitionLanguages, id: \.code) { lang in
                Button {
                    recorder.recognitionLanguage = lang.code
                    translationService.syncSourceLanguage(withMeetingLanguage: lang.code)
                    checkLanguageAvailability()
                    checkWhisperLanguageSupport()
                } label: {
                    HStack {
                        Text(lang.name)
                        if recorder.recognitionLanguage == lang.code {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Divider()

            Button("Download language models...") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "globe")
                    .font(.system(size: 10))
                Text(currentLanguageName)
                    .font(.system(size: 10, weight: .medium))
                if languageModelMissing || whisperLanguageUnsupported {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.yellow)
                }
            }
            .foregroundStyle((languageModelMissing || whisperLanguageUnsupported) ? .yellow : Theme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.10), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(recorder.isRecording)
        .onAppear { checkLanguageAvailability() }
    }

    private var currentLanguageName: String {
        MeetingRecorder.supportedRecognitionLanguages
            .first { $0.code == recorder.recognitionLanguage }?.name ?? recorder.recognitionLanguage
    }

    private func checkLanguageAvailability() {
        let code = recorder.recognitionLanguage
        DispatchQueue.global(qos: .utility).async {
            let available: Bool
            if let recognizer = SFSpeechRecognizer(locale: Locale(identifier: code)) {
                available = recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
            } else {
                available = false
            }
            DispatchQueue.main.async {
                languageModelMissing = !available
            }
        }
    }

    private func checkWhisperLanguageSupport() {
        let code = recorder.recognitionLanguage
        if MeetingLanguage.isEnglish(code) {
            whisperLanguageUnsupported = false
            return
        }
        whisperLanguageUnsupported = !recorder.whisperEngine.supportsRecognitionLanguage(code)
    }

    private var suggestionControls: some View {
        let platform = SuggestionCoordinator.availabilityStatus()
        return VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: $suggestionsEnabled) {
                Label("Suggestions", systemImage: "lightbulb")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        suggestionsEnabled && platform.enabled ? Theme.accentSoft : Theme.textSecondary
                    )
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(!platform.enabled)
            .help(
                platform.enabled
                    ? "Show AI-suggested questions during meetings"
                    : platform.reason
            )

            if !platform.enabled {
                Text(platform.reason)
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.textMuted)
                    .lineLimit(2)
                    .frame(maxWidth: 200, alignment: .leading)
            }
        }
        .opacity(platform.enabled ? 1 : 0.7)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var translationControls: some View {
        HStack(spacing: 8) {
            if translationService.isAvailable {
                Toggle(isOn: $translationService.isEnabled) {
                    Label("Translate", systemImage: "globe")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(translationService.isEnabled ? Theme.accentSoft : Theme.textMuted)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                if translationService.isEnabled {
                    Picker("", selection: $translationService.targetLanguageCode) {
                        ForEach(TranslationService.supportedLanguages, id: \.code) { lang in
                            Text(lang.name).tag(lang.code)
                        }
                    }
                    .frame(width: 130)
                    .controlSize(.small)
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var shouldShowTranslation: Bool {
        translationService.isEnabled &&
        (translationService.displayMode == .bilingual || translationService.displayMode == .translated)
    }

    // MARK: - OBS-Style Icon Buttons

    private var micMuteButton: some View {
        Button {
            recorder.micMuted.toggle()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: recorder.micMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(recorder.micMuted ? Theme.redBright : Theme.accentSoft)
                Text(recorder.micMuted ? "Muted" : "Mic")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(recorder.micMuted ? Theme.redBright.opacity(0.8) : Theme.textMuted)
            }
            .frame(width: 40, height: 34)
            .background(
                recorder.micMuted
                    ? Color.red.opacity(0.15)
                    : Theme.accent.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(recorder.micMuted ? Color.red.opacity(0.3) : Theme.accent.opacity(0.2), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var saveAudioButton: some View {
        Button {
            if !recorder.isRecording {
                recorder.saveAudio.toggle()
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: recorder.saveAudio ? "internaldrive.fill" : "internaldrive")
                    .font(.system(size: 13))
                    .foregroundStyle(recorder.saveAudio ? Theme.accentSoft : Theme.textMuted)
                Text("Save")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(recorder.saveAudio ? Theme.textMuted : Theme.textMuted.opacity(0.5))
            }
            .frame(width: 40, height: 34)
            .background(
                recorder.saveAudio
                    ? Theme.accent.opacity(0.12)
                    : Color.white.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(recorder.saveAudio ? Theme.accent.opacity(0.2) : Color.white.opacity(0.08), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .opacity(recorder.isRecording ? 0.5 : 1.0)
        .help(
            recorder.saveAudio
                ? "Keep mic/system audio files in the session folder after final transcription"
                : "Discard audio after final transcription (final transcript still generated)"
        )
    }

    private var keepAwakeButton: some View {
        let activeForSession = recorder.isRecording || recorder.isBusyAfterStop
        return Button {
            preventSleepWhileRecording.toggle()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: preventSleepWhileRecording && activeForSession ? "moon.zzz.fill" : "moon.zzz")
                    .font(.system(size: 13))
                    .foregroundStyle(
                        preventSleepWhileRecording && activeForSession ? Theme.accentSoft : Theme.textMuted
                    )
                Text("Awake")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Theme.textMuted.opacity(preventSleepWhileRecording ? 1 : 0.5))
            }
            .frame(width: 40, height: 34)
            .background(
                preventSleepWhileRecording && activeForSession
                    ? Theme.accent.opacity(0.12)
                    : Color.white.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(
                        preventSleepWhileRecording && activeForSession
                            ? Theme.accent.opacity(0.2)
                            : Color.white.opacity(0.08),
                        lineWidth: 0.5
                    )
            )
        }
        .buttonStyle(.plain)
        .opacity(preventSleepWhileRecording && !activeForSession ? 0.85 : 1)
        .help(
            activeForSession
                ? "Preventing idle system and display sleep for this recording session."
                : "When on (default), idle sleep is prevented only while Recording or finishing transcription—not while the app is idle."
        )
    }

    // MARK: - Font Size Controls

    private var fontSizeControls: some View {
        HStack(spacing: 2) {
            Button { decreaseFontScale() } label: {
                Text("A")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(fontScale <= fontScaleMin)
            .help("Decrease font size (⌘-)")

            Text("\(Int(fontScale * 100))%")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 34)
                .onTapGesture { resetFontScale() }
                .help("Reset to default (⌘0)")

            Button { increaseFontScale() } label: {
                Text("A")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(fontScale >= fontScaleMax)
            .help("Increase font size (⌘+)")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(Color.white.opacity(0.12), in: Capsule())
        .overlay(Capsule().stroke(Theme.borderLight, lineWidth: 0.5))
    }

    private var fontSizeControlsCompact: some View {
        HStack(spacing: 1) {
            Button { decreaseFontScale() } label: {
                Text("A")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(fontScale <= fontScaleMin)

            Button { increaseFontScale() } label: {
                Text("A")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(fontScale >= fontScaleMax)
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 1)
        .background(Color.white.opacity(0.10), in: Capsule())
    }

    // MARK: - Summary Generation

    private func resetSummaryUI() {
        showSummary = false
        summaryService.reset()
    }

    private func generateSummary() {
        guard recorder.canSummarize else { return }
        showSummary = true
        Task {
            await summaryService.generateSummary(
                fromTranscriptText: recorder.finalTranscriptText,
                modelName: summaryModelManager.selectedModel,
                outputLanguageInstruction: MeetingLanguage.outputLanguageInstruction(for: recorder.recognitionLanguage)
            )
            if !summaryService.streamingText.isEmpty, !recorder.exportedFilePath.isEmpty {
                saveSummaryToExport()
            }
        }
    }

    private func saveSummaryToExport() {
        let path = recorder.exportedFilePath
        guard !path.isEmpty, !summaryService.streamingText.isEmpty else { return }
        let sessionDir = URL(fileURLWithPath: path)
        let summaryURL = sessionDir.appendingPathComponent("summary.md")
        try? summaryService.streamingText.write(to: summaryURL, atomically: true, encoding: .utf8)
        ScriptExporter.updateTranscriptStatus(
            in: sessionDir,
            status: .final,
            entryCount: nil,
            engine: nil,
            hasSummary: true
        )
    }

    // MARK: - Translation

    private func updateSuggestionContext() {
        guard suggestionsActive else { return }

        var buffer = RollingContextBuffer(windowSeconds: 180)
        buffer.ingest(entries: recorder.entries)
        rollingContextText = buffer.contextText

        suggestionCoordinator.processEntries(
            recorder.entries,
            isRecording: recorder.isRecording
        )
    }

    private func indicesNeedingTranslation(in entries: [TranscriptEntry]) -> [Int] {
        let targetCode = translationService.targetLanguageCode
        var indices: [Int] = []
        for i in entries.indices {
            let e = entries[i]
            guard e.isCommitted else { continue }
            if entryNeedsTranslation(e, targetCode: targetCode) {
                indices.append(i)
            }
        }

        if let lastIdx = entries.indices.last,
           !entries[lastIdx].isCommitted,
           entries[lastIdx].text.count > 20 {
            let e = entries[lastIdx]
            if entryNeedsTranslation(e, targetCode: targetCode) {
                indices.append(lastIdx)
            }
        }

        return indices
    }

    private func entryNeedsTranslation(_ entry: TranscriptEntry, targetCode: String) -> Bool {
        entry.translatedText == nil
            || entry.translatedTargetLanguageCode != targetCode
            || (entry.translatedSourceText != nil && entry.translatedSourceText != entry.text)
    }

    private func invalidateTranslationCache() {
        guard !recorder.entries.isEmpty else { return }
        var copy = recorder.entries
        for index in copy.indices {
            copy[index].translatedText = nil
            copy[index].translatedSourceText = nil
            copy[index].translatedTargetLanguageCode = nil
        }
        recorder.entries = copy
        translationService.clearSession()
    }

    private func translateCommittedEntries() {
        guard translationService.isEnabled, translationService.isAvailable else { return }

        let entries = recorder.entries
        guard !entries.isEmpty else { return }

        let indicesToTranslate = indicesNeedingTranslation(in: entries)
        guard !indicesToTranslate.isEmpty else { return }

        mplog("Translation: scheduling \(indicesToTranslate.count) entries")
        for idx in indicesToTranslate {
            guard idx < recorder.entries.count else { continue }
            let entry = recorder.entries[idx]
            translationService.scheduleTranslation(entryID: entry.id, text: entry.text)
        }
    }

    private func applyTranslation(entryID: UUID, source: String, translated: String) {
        guard let idx = recorder.entries.firstIndex(where: { $0.id == entryID }) else { return }
        var copy = recorder.entries
        copy[idx].translatedText = translated
        copy[idx].translatedSourceText = source
        copy[idx].translatedTargetLanguageCode = translationService.targetLanguageCode
        recorder.entries = copy
    }

    // MARK: - Helpers

    private func speakerColor(_ speaker: String) -> Color {
        if speaker == "You" { return Theme.accent }
        if speaker == "Remote" { return .orange }
        if speaker.hasPrefix("Speaker "),
           let num = Int(speaker.dropFirst(8)),
           num >= 1, num <= Self.speakerPalette.count {
            return Self.speakerPalette[num - 1]
        }
        return Theme.textSecondary
    }

    private static let speakerPalette: [Color] = [
        .orange, .green, .purple, .pink, .cyan, .mint, .indigo, .brown
    ]
}

// MARK: - Top Bar Icon Button

private struct TopBarIconButton: View {
    let systemName: String
    var isActive: Bool = false
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12))
                .foregroundStyle(isActive ? Theme.accent : Theme.textSecondary)
                .frame(width: 28, height: 28)
                .background(
                    isActive ? Theme.accent.opacity(0.18) : Color.white.opacity(0.12),
                    in: Circle()
                )
                .overlay(
                    Circle()
                        .stroke(
                            isActive ? Theme.accent.opacity(0.35) : Theme.borderLight,
                            lineWidth: 0.5
                        )
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Pulse Animation

private struct PulseAnimation: ViewModifier {
    @State private var pulse = false

    func body(content: Content) -> some View {
        content
            .opacity(pulse ? 0.4 : 1.0)
            .animation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true), value: pulse)
            .onAppear { pulse = true }
    }
}

private struct RecordingDisclaimerAlertModifier: ViewModifier {
    @Binding var isPresented: Bool
    var onAccept: () -> Void

    func body(content: Content) -> some View {
        content.alert("Recording Notice", isPresented: $isPresented) {
            Button("I Understand & Agree", action: onAccept)
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Recording conversations may be subject to local consent laws. In many jurisdictions, all participants must be informed and consent before being recorded.\n\nYou are solely responsible for complying with applicable laws. By proceeding, you acknowledge this responsibility.")
        }
    }
}

private struct ScheduledRecordingConflictAlertModifier: ViewModifier {
    @ObservedObject var coordinator: ScheduleCoordinator

    private var isPresented: Binding<Bool> {
        Binding(
            get: { coordinator.conflictPrompt != nil },
            set: { if !$0 { coordinator.conflictPrompt = nil } }
        )
    }

    func body(content: Content) -> some View {
        content.alert("Scheduled recording", isPresented: isPresented) {
            Button("Stop current & start scheduled") {
                coordinator.acceptConflict()
            }
            Button("Not now", role: .cancel) {
                coordinator.declineConflict()
            }
        } message: {
            if let item = coordinator.conflictPrompt {
                Text("“\(item.title)” is due now, but you are already recording. Stop the current session and start the scheduled one?")
            }
        }
    }
}

// MARK: - Translation Task Modifier

#if SCRIPTA_HAS_TRANSLATION && canImport(Translation)
import Translation

@available(macOS 15.0, *)
private struct TranslationTaskModifierImpl: ViewModifier {
    @ObservedObject var translationService: TranslationService
    @State private var config: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .translationTask(config) { session in
                await translationService.attachSession(session)
                while !Task.isCancelled {
                    await translationService.runQueuedTranslations(using: session)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                await MainActor.run {
                    translationService.clearSession()
                }
            }
            .onAppear { updateConfig() }
            .onChange(of: translationService.isEnabled) { updateConfig() }
            .onChange(of: translationService.configurationNeedsUpdate) {
                if translationService.configurationNeedsUpdate {
                    updateConfig()
                    translationService.configurationNeedsUpdate = false
                }
            }
    }

    private func updateConfig() {
        translationService.clearSession()
        guard translationService.isEnabled, translationService.isAvailable else {
            config = nil
            return
        }
        config = translationService.makeConfiguration()
    }
}

private struct TranslationTaskModifier: ViewModifier {
    @ObservedObject var translationService: TranslationService

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.modifier(TranslationTaskModifierImpl(translationService: translationService))
        } else {
            content
        }
    }
}
#else
private struct TranslationTaskModifier: ViewModifier {
    @ObservedObject var translationService: TranslationService
    func body(content: Content) -> some View { content }
}
#endif
