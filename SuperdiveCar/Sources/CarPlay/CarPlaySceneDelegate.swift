import CarPlay
import SuperdiveCore
import UIKit

/// CarPlay Template Application Scene delegate exposing Superdive across four eyes-free tabs:
/// Drive (voice + quick actions), T3 Code (threads + detail actions), Mac (live status, review
/// approval alert, session controls), and Controls (spoken replies, language, routing target).
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPInterfaceControllerDelegate {
    private enum VoiceStateID {
        static let listening = "listening"
        static let thinking = "thinking"
        static let speaking = "speaking"
    }

    private static let pollInterval: Duration = .seconds(8)

    private var interfaceController: CPInterfaceController?
    private var tabBarTemplate: CPTabBarTemplate?
    private var driveTemplate: CPListTemplate?
    private var t3Template: CPListTemplate?
    private var macTemplate: CPListTemplate?
    private var controlsTemplate: CPListTemplate?

    private var voiceControlTemplate: CPVoiceControlTemplate?
    private var isVoiceControlPresented = false
    private var activeVoiceStateID: String?

    private var activeThreadDetailTemplate: CPInformationTemplate?
    private var activeThreadDetailID: String?

    private var pollingTask: Task<Void, Never>?

    private var controller: CarAppController { CarAppController.shared }

    // MARK: - CPTemplateApplicationSceneDelegate

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        self.interfaceController = interfaceController
        interfaceController.delegate = self

        let drive = CPListTemplate(title: "Drive", sections: buildDriveSections())
        drive.tabTitle = "Drive"
        drive.tabImage = symbolImage("mic.fill")
        self.driveTemplate = drive

        let t3 = CPListTemplate(title: "T3 Code", sections: buildT3Sections())
        t3.tabTitle = "T3 Code"
        t3.tabImage = symbolImage("chevron.left.forwardslash.chevron.right")
        self.t3Template = t3

        let mac = CPListTemplate(title: "Mac", sections: buildMacSections())
        mac.tabTitle = "Mac"
        mac.tabImage = symbolImage("desktopcomputer")
        mac.showsTabBadge = controller.macStatus?.pendingReview != nil
        self.macTemplate = mac

        let controls = CPListTemplate(title: "Controls", sections: buildControlsSections())
        controls.tabTitle = "Controls"
        controls.tabImage = symbolImage("slider.horizontal.3")
        self.controlsTemplate = controls

        let allTabs: [CPTemplate] = [drive, t3, mac, controls]
        let maxTabs = max(1, CPTabBarTemplate.maximumTabCount)
        let tabBar = CPTabBarTemplate(templates: Array(allTabs.prefix(maxTabs)))
        self.tabBarTemplate = tabBar

        interfaceController.setRootTemplate(tabBar, animated: false) { _, _ in }

        controller.onStateChanged = { [weak self] in
            self?.handleControllerStateChanged()
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.controller.refreshAll()
            self.refreshAllTemplates()
        }

        startPolling()
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        pollingTask?.cancel()
        pollingTask = nil

        controller.onStateChanged = nil
        interfaceController.delegate = nil

        self.interfaceController = nil
        tabBarTemplate = nil
        driveTemplate = nil
        t3Template = nil
        macTemplate = nil
        controlsTemplate = nil
        voiceControlTemplate = nil
        isVoiceControlPresented = false
        activeVoiceStateID = nil
        activeThreadDetailTemplate = nil
        activeThreadDetailID = nil
    }

    // MARK: - CPInterfaceControllerDelegate

    func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        if aTemplate === voiceControlTemplate {
            isVoiceControlPresented = false
            voiceControlTemplate = nil
            activeVoiceStateID = nil
            if controller.isListening {
                controller.stopListening(commit: true)
            }
        } else if aTemplate === activeThreadDetailTemplate {
            activeThreadDetailTemplate = nil
            activeThreadDetailID = nil
        }
    }

    // MARK: - Reactive Refresh & Polling

    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self else { break }
                await self.controller.refreshAll()
            }
        }
    }

    private func handleControllerStateChanged() {
        refreshAllTemplates()
        syncVoiceControlTemplate()
    }

    private func refreshAllTemplates() {
        driveTemplate?.updateSections(buildDriveSections())
        t3Template?.updateSections(buildT3Sections())
        macTemplate?.updateSections(buildMacSections())
        macTemplate?.showsTabBadge = controller.macStatus?.pendingReview != nil
        controlsTemplate?.updateSections(buildControlsSections())
        refreshActiveThreadDetailIfNeeded()
    }

    // MARK: - Tab 1: Drive

    private func buildDriveSections() -> [CPListSection] {
        // Section 1: Voice Control
        let talkTitle = controller.isListening ? "Listening — Tap to Send" : "Talk to Superdive"
        let talkDetail: String
        if controller.isListening {
            let live = controller.subtitleText.trimmingCharacters(in: .whitespacesAndNewlines)
            talkDetail = live.isEmpty ? "Speak now, then tap to send" : live
        } else if !controller.hasElevenLabsKey {
            talkDetail = "Add ElevenLabs key in Superdive on iPhone"
        } else {
            talkDetail = "\(controller.settings.routingMode.label) · \(currentLanguagePresetLabel())"
        }
        let talkImage = symbolImage(controller.isListening ? "waveform.circle.fill" : "mic.circle.fill")
        let talkItem = CPListItem(text: talkTitle, detailText: talkDetail, image: talkImage)
        talkItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.controller.isListening {
                    self.controller.stopListening(commit: true)
                } else {
                    self.startVoiceControl(targetThreadID: nil, forceTarget: nil, createNewThread: false)
                }
            }
            completion()
        }

        let statusItem = buildDriveStatusItem()
        let voiceSection = CPListSection(items: [talkItem, statusItem], header: "Voice Control", sectionIndexTitle: nil)

        // Section 2: Quick Actions
        let t3QuickItem = CPListItem(
            text: "What's running in T3 Code?",
            detailText: controller.isT3Paired
                ? "\(controller.t3Snapshot.threads.count) threads"
                : "Not paired",
            image: symbolImage("list.bullet.rectangle")
        )
        t3QuickItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                _ = await self?.controller.submitCommand("What's running in T3 Code?", source: "carplay")
            }
            completion()
        }

        let macQuickItem = CPListItem(
            text: "Check Mac status",
            detailText: macQuickDetail(),
            image: symbolImage("desktopcomputer")
        )
        macQuickItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.checkAndSpeakMacStatus()
            }
            completion()
        }

        let stopQuickItem = CPListItem(
            text: "Stop current task",
            detailText: "Stop Mac task or running T3 thread",
            image: symbolImage("stop.circle.fill")
        )
        stopQuickItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.controller.stopSpeaking()
                if self.controller.isListening {
                    self.controller.stopListening(commit: false)
                }
                _ = await self.controller.submitCommand("stop", source: "carplay")
            }
            completion()
        }

        let readLastItem = CPListItem(
            text: "Read last reply aloud",
            detailText: lastReplyPreview() ?? "No replies yet",
            image: symbolImage("speaker.wave.2.fill")
        )
        readLastItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let text = self.lastReplyPreview() ?? "No replies yet."
                self.controller.readAloud(text)
            }
            completion()
        }

        let quickSection = CPListSection(
            items: [t3QuickItem, macQuickItem, stopQuickItem, readLastItem],
            header: "Quick Actions",
            sectionIndexTitle: nil
        )

        return cappedSections([voiceSection, quickSection])
    }

    private func buildDriveStatusItem() -> CPListItem {
        if let review = controller.macStatus?.pendingReview {
            let item = CPListItem(
                text: "Review Waiting — Tap to Decide",
                detailText: review.summary,
                image: symbolImage("exclamationmark.triangle.fill"),
                accessoryImage: nil,
                accessoryType: .disclosureIndicator
            )
            item.handler = { [weak self] _, completion in
                Task { @MainActor [weak self] in
                    self?.presentReviewAlert(for: review)
                }
                completion()
            }
            return item
        }

        let liveSubtitle = controller.subtitleText.trimmingCharacters(in: .whitespacesAndNewlines)
        let latestHistoryReply = controller.history.first?.reply.trimmingCharacters(in: .whitespacesAndNewlines)

        let title: String
        let detail: String
        let symbol: String

        if controller.isBusy {
            title = "Working…"
            detail = liveSubtitle.isEmpty ? "Sending command" : liveSubtitle
            symbol = "ellipsis.circle.fill"
        } else if controller.isSpeaking {
            title = "Speaking"
            detail = liveSubtitle.isEmpty ? (latestHistoryReply ?? "Playing reply") : liveSubtitle
            symbol = "speaker.wave.3.fill"
        } else if !liveSubtitle.isEmpty {
            title = controller.subtitleKind == .reply ? "Latest Reply" : "Status"
            detail = liveSubtitle
            symbol = controller.subtitleKind == .reply ? "text.bubble.fill" : "info.circle.fill"
        } else if let latestHistoryReply, !latestHistoryReply.isEmpty {
            title = "Latest Reply"
            detail = latestHistoryReply
            symbol = "text.bubble.fill"
        } else {
            title = "Superdive Status"
            detail = connectionOverviewText()
            symbol = "checkmark.circle.fill"
        }

        let item = CPListItem(text: title, detailText: detail, image: symbolImage(symbol))
        item.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let text = self.lastReplyPreview() {
                    self.controller.readAloud(text)
                } else {
                    await self.controller.refreshAll()
                }
            }
            completion()
        }
        return item
    }

    // MARK: - Tab 2: T3 Code

    private func buildT3Sections() -> [CPListSection] {
        // Section 1: Actions
        let newThreadItem = CPListItem(
            text: "+ New Thread by Voice",
            detailText: controller.isT3Paired ? "Speak a prompt for a new thread" : "Pair T3 Code on iPhone first",
            image: symbolImage("plus.bubble.fill")
        )
        newThreadItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                self?.startVoiceControl(targetThreadID: nil, forceTarget: .t3Code, createNewThread: true)
            }
            completion()
        }

        let refreshItem = CPListItem(
            text: "Refresh Threads",
            detailText: controller.isT3Paired
                ? (controller.t3Connected ? "Connected" : (controller.t3Error ?? "Tap to refresh"))
                : "Not paired",
            image: symbolImage("arrow.clockwise")
        )
        refreshItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.controller.refreshT3Code()
            }
            completion()
        }

        let actionsSection = CPListSection(items: [newThreadItem, refreshItem], header: nil, sectionIndexTitle: nil)

        // Section 2: Threads (strictly capped to CarPlay maximumItemCount - 4)
        var threadItems: [CPListItem] = []

        if !controller.isT3Paired {
            let unpaired = CPListItem(
                text: "T3 Code Not Paired",
                detailText: "Pair T3 Code in Superdive on iPhone",
                image: symbolImage("link.badge.plus")
            )
            unpaired.isEnabled = false
            threadItems.append(unpaired)
        } else {
            let ordered = controller.orderedT3Threads
            if ordered.isEmpty {
                let empty = CPListItem(
                    text: controller.t3Error != nil ? "T3 Code Unreachable" : "No Threads Yet",
                    detailText: controller.t3Error ?? "Tap Refresh or create one by voice",
                    image: symbolImage("terminal")
                )
                empty.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.controller.refreshT3Code()
                    }
                    completion()
                }
                threadItems.append(empty)
            } else {
                let maxThreadRows = min(ordered.count, max(1, Int(CPListTemplate.maximumItemCount) - 4))
                for thread in ordered.prefix(maxThreadRows) {
                    let detail = threadDetailSubtitle(for: thread)
                    let item = CPListItem(
                        text: thread.title,
                        detailText: detail,
                        image: symbolImage(threadSymbolName(for: thread.status)),
                        accessoryImage: nil,
                        accessoryType: .disclosureIndicator
                    )
                    let threadID = thread.id
                    item.handler = { [weak self] _, completion in
                        Task { @MainActor [weak self] in
                            self?.pushThreadDetail(threadID: threadID)
                        }
                        completion()
                    }
                    threadItems.append(item)
                }
            }
        }

        let threadsSection = CPListSection(items: threadItems, header: "Threads", sectionIndexTitle: nil)
        return cappedSections([actionsSection, threadsSection])
    }

    private func pushThreadDetail(threadID: String) {
        guard let interfaceController,
              let thread = controller.t3Snapshot.threads.first(where: { $0.id == threadID }) else {
            return
        }

        let infoTemplate = CPInformationTemplate(
            title: thread.title,
            layout: .leading,
            items: buildThreadInfoItems(for: thread),
            actions: buildThreadInfoActions(for: thread)
        )
        activeThreadDetailTemplate = infoTemplate
        activeThreadDetailID = thread.id
        interfaceController.pushTemplate(infoTemplate, animated: true) { _, _ in }
    }

    private func refreshActiveThreadDetailIfNeeded() {
        guard let template = activeThreadDetailTemplate,
              let threadID = activeThreadDetailID,
              let thread = controller.t3Snapshot.threads.first(where: { $0.id == threadID }) else {
            return
        }
        template.title = thread.title
        template.items = buildThreadInfoItems(for: thread)
        template.actions = buildThreadInfoActions(for: thread)
    }

    private func buildThreadInfoItems(for thread: T3CodeThread) -> [CPInformationItem] {
        var items: [CPInformationItem] = [
            CPInformationItem(title: "Status", detail: formattedStatus(thread.status)),
        ]
        if let projectName = controller.projectName(for: thread), !projectName.isEmpty {
            items.append(CPInformationItem(title: "Project", detail: projectName))
        }
        if let summary = thread.latestTurnSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            items.append(CPInformationItem(title: "Latest Update", detail: summary))
        }
        if let updatedAt = thread.updatedAt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !updatedAt.isEmpty {
            items.append(CPInformationItem(title: "Updated", detail: updatedAt))
        }
        return items
    }

    private func buildThreadInfoActions(for thread: T3CodeThread) -> [CPTextButton] {
        let threadID = thread.id
        let speakButton = CPTextButton(title: "Speak to Thread", textStyle: .confirm) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.startVoiceControl(targetThreadID: threadID, forceTarget: .t3Code, createNewThread: false)
            }
        }

        let readStatusButton = CPTextButton(title: "Read Status", textStyle: .normal) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let live = self.controller.t3Snapshot.threads.first(where: { $0.id == threadID }) ?? thread
                let project = self.controller.projectName(for: live)
                var parts = ["\(live.title) is \(live.status)."]
                if let project, !project.isEmpty {
                    parts.append("Project \(project).")
                }
                if let summary = live.latestTurnSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !summary.isEmpty {
                    parts.append(summary)
                }
                self.controller.readAloud(parts.joined(separator: " "))
            }
        }

        let stopButton = CPTextButton(title: "Stop Thread", textStyle: .cancel) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.controller.interruptT3Thread(threadID)
            }
        }

        return [speakButton, readStatusButton, stopButton]
    }

    // MARK: - Tab 3: Mac

    private func buildMacSections() -> [CPListSection] {
        var sections: [CPListSection] = []

        // Section 1: Mac Superdive
        let statusTitle: String
        let statusDetail: String
        let statusSymbol: String

        if !controller.isMacPaired {
            statusTitle = "Mac Not Paired"
            statusDetail = "Pair Mac Superdive in Settings on iPhone"
            statusSymbol = "desktopcomputer"
        } else if let status = controller.macStatus {
            let name = status.machineName.trimmingCharacters(in: .whitespacesAndNewlines)
            statusTitle = name.isEmpty
                ? (controller.settings.macRemote.label.isEmpty ? "Mac Superdive" : controller.settings.macRemote.label)
                : name
            var parts = [formattedStatus(status.state)]
            if let app = status.frontmostApp?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
                parts.append(app)
            }
            if !controller.macConnected, let err = controller.macError, !err.isEmpty {
                statusDetail = err
                statusSymbol = "wifi.exclamationmark"
            } else {
                statusDetail = parts.joined(separator: " · ")
                statusSymbol = "desktopcomputer"
            }
        } else {
            let label = controller.settings.macRemote.label.trimmingCharacters(in: .whitespacesAndNewlines)
            statusTitle = label.isEmpty ? "Mac Superdive" : label
            statusDetail = controller.macError ?? (controller.macConnected ? "Connected" : "Tap to refresh")
            statusSymbol = controller.macConnected ? "desktopcomputer" : "wifi.exclamationmark"
        }

        let statusItem = CPListItem(text: statusTitle, detailText: statusDetail, image: symbolImage(statusSymbol))
        statusItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.checkAndSpeakMacStatus()
            }
            completion()
        }

        let commandItem = CPListItem(
            text: "Command Mac by Voice",
            detailText: controller.isMacPaired ? "Speak a command for your Mac" : "Pair your Mac on iPhone first",
            image: symbolImage("mic.fill")
        )
        commandItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                self?.startVoiceControl(targetThreadID: nil, forceTarget: .macDesktop, createNewThread: false)
            }
            completion()
        }

        sections.append(
            CPListSection(items: [statusItem, commandItem], header: "Mac Superdive", sectionIndexTitle: nil)
        )

        // Optional Section: Review Waiting
        if let review = controller.macStatus?.pendingReview {
            var reviewDetails: [String] = []
            if let app = review.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
                reviewDetails.append(app)
            }
            if let warning = review.warning?.trimmingCharacters(in: .whitespacesAndNewlines), !warning.isEmpty {
                reviewDetails.append(warning)
            }
            let detailText = reviewDetails.isEmpty ? "Tap to Approve or Decline" : reviewDetails.joined(separator: " · ")

            let reviewItem = CPListItem(
                text: review.summary,
                detailText: detailText,
                image: symbolImage("exclamationmark.triangle.fill"),
                accessoryImage: nil,
                accessoryType: .disclosureIndicator
            )
            reviewItem.handler = { [weak self] _, completion in
                Task { @MainActor [weak self] in
                    self?.presentReviewAlert(for: review)
                }
                completion()
            }
            sections.append(
                CPListSection(items: [reviewItem], header: "Review Waiting", sectionIndexTitle: nil)
            )
        }

        // Section: Controls
        let pauseItem = CPListItem(text: "Pause", detailText: "Pause active Mac task", image: symbolImage("pause.circle.fill"))
        pauseItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.controller.sendMacControl(.pause)
            }
            completion()
        }

        let resumeItem = CPListItem(text: "Resume", detailText: "Resume paused Mac task", image: symbolImage("play.circle.fill"))
        resumeItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.controller.sendMacControl(.resume)
            }
            completion()
        }

        let stopItem = CPListItem(text: "Stop", detailText: "Stop current Mac task", image: symbolImage("stop.circle.fill"))
        stopItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.controller.sendMacControl(.stop)
            }
            completion()
        }

        let refreshItem = CPListItem(text: "Refresh Mac", detailText: "Fetch latest Mac status", image: symbolImage("arrow.clockwise"))
        refreshItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.controller.refreshMacStatus()
            }
            completion()
        }

        sections.append(
            CPListSection(items: [pauseItem, resumeItem, stopItem, refreshItem], header: "Controls", sectionIndexTitle: nil)
        )

        return cappedSections(sections)
    }

    private func presentReviewAlert(for review: RemotePendingReview) {
        guard let interfaceController else { return }

        var variants: [String] = []
        if let app = review.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            variants.append("\(app): \(review.summary)")
        }
        variants.append(review.summary)
        // The shortest, for a narrow screen: still with the name of the agent that asks.
        variants.append(review.askedBy.map { "\($0): approve Mac action?" } ?? "Approve Mac action?")

        let approveAction = CPAlertAction(title: "Approve", style: .default) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismissModalIfPresent()
                await self?.controller.sendMacControl(.approve, review: review)
            }
        }

        let declineAction = CPAlertAction(title: "Decline", style: .destructive) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismissModalIfPresent()
                await self?.controller.sendMacControl(.decline, review: review)
            }
        }

        let alert = CPAlertTemplate(titleVariants: variants, actions: [approveAction, declineAction])

        if interfaceController.presentedTemplate != nil {
            interfaceController.dismissTemplate(animated: false) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.isVoiceControlPresented = false
                    self?.voiceControlTemplate = nil
                    self?.activeVoiceStateID = nil
                    self?.interfaceController?.presentTemplate(alert, animated: true) { _, _ in }
                }
            }
        } else {
            interfaceController.presentTemplate(alert, animated: true) { _, _ in }
        }
    }

    // MARK: - Tab 4: Controls

    private func buildControlsSections() -> [CPListSection] {
        let repliesOn = controller.settings.voiceReply.enabled
        let spokenToggleItem = CPListItem(
            text: "Spoken Replies (ElevenLabs v4)",
            detailText: repliesOn ? "On — Tap to mute replies" : "Off — Tap to enable replies",
            image: symbolImage(repliesOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
        )
        spokenToggleItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.controller.toggleVoiceReplies()
                self.refreshAllTemplates()
            }
            completion()
        }

        let muteNowItem = CPListItem(
            text: "Mute Now",
            detailText: controller.isSpeaking ? "Speaking — Tap to silence" : "Silence spoken audio",
            image: symbolImage("speaker.slash.circle.fill")
        )
        muteNowItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                self?.controller.stopSpeaking()
            }
            completion()
        }

        let languageItem = CPListItem(
            text: "Language",
            detailText: currentLanguagePresetLabel(),
            image: symbolImage("globe")
        )
        languageItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                self?.cycleLanguagePreset()
            }
            completion()
        }

        let targetItem = CPListItem(
            text: "Default Target",
            detailText: controller.settings.routingMode.label,
            image: symbolImage("arrow.triangle.branch")
        )
        targetItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                self?.cycleRoutingMode()
            }
            completion()
        }

        let speechSection = CPListSection(
            items: [spokenToggleItem, muteNowItem],
            header: "Spoken Replies",
            sectionIndexTitle: nil
        )
        let routingSection = CPListSection(
            items: [languageItem, targetItem],
            header: "Voice & Routing",
            sectionIndexTitle: nil
        )

        return cappedSections([speechSection, routingSection])
    }

    private func currentLanguagePresetLabel() -> String {
        let primary = controller.settings.voiceLanguage
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let secondary = controller.settings.secondaryVoiceLanguage
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if primary.isEmpty || primary == CarLanguageOption.auto {
            return "Auto (Multilingual)"
        }
        if primary == "et" && secondary == "en" {
            return "Estonian + English"
        }
        if primary == "en" && secondary == "et" {
            return "English + Estonian"
        }
        let primaryName = CarLanguageOption.displayName(for: primary)
        if !secondary.isEmpty && secondary != CarLanguageOption.auto && secondary != primary {
            return "\(primaryName) + \(CarLanguageOption.displayName(for: secondary))"
        }
        return primaryName
    }

    private func cycleLanguagePreset() {
        let primary = controller.settings.voiceLanguage
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let secondary = controller.settings.secondaryVoiceLanguage
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if primary.isEmpty || primary == CarLanguageOption.auto {
            controller.settings.voiceLanguage = "et"
            controller.settings.secondaryVoiceLanguage = "en"
        } else if primary == "et" && secondary == "en" {
            controller.settings.voiceLanguage = "en"
            controller.settings.secondaryVoiceLanguage = "et"
        } else {
            controller.settings.voiceLanguage = CarLanguageOption.auto
            controller.settings.secondaryVoiceLanguage = ""
        }
        refreshAllTemplates()
    }

    private func cycleRoutingMode() {
        switch controller.settings.routingMode {
        case .auto:
            controller.settings.routingMode = .t3Code
        case .t3Code:
            controller.settings.routingMode = .macDesktop
        case .macDesktop:
            controller.settings.routingMode = .auto
        }
        refreshAllTemplates()
    }

    // MARK: - Voice Control Modal Template

    private func startVoiceControl(
        targetThreadID: String?,
        forceTarget: CarRoutingMode?,
        createNewThread: Bool
    ) {
        // If no ElevenLabs key is configured, let controller surface the guidance cleanly without
        // presenting an empty voice control modal.
        guard controller.hasElevenLabsKey else {
            controller.startVoiceSession(
                targetThreadID: targetThreadID,
                forceTarget: forceTarget,
                createNewThread: createNewThread,
                source: "carplay"
            )
            return
        }

        let listeningTitle: String
        if createNewThread {
            listeningTitle = "New T3 Thread — Listening…"
        } else if let targetThreadID,
                  let title = controller.t3Snapshot.threads.first(where: { $0.id == targetThreadID })?.title {
            listeningTitle = "\(title) — Listening…"
        } else if forceTarget == .macDesktop {
            listeningTitle = "Mac — Listening…"
        } else {
            listeningTitle = "Listening…"
        }

        let listeningState = CPVoiceControlState(
            identifier: VoiceStateID.listening,
            titleVariants: [listeningTitle, "Listening…"],
            image: voiceStateImage("mic.circle.fill", tint: .systemRed),
            repeats: false
        )
        let thinkingState = CPVoiceControlState(
            identifier: VoiceStateID.thinking,
            titleVariants: ["Thinking…", "Working…"],
            image: voiceStateImage("ellipsis.circle.fill", tint: .systemIndigo),
            repeats: false
        )
        let speakingState = CPVoiceControlState(
            identifier: VoiceStateID.speaking,
            titleVariants: ["Speaking…", "Replying…"],
            image: voiceStateImage("waveform.circle.fill", tint: .systemGreen),
            repeats: false
        )

        let template = CPVoiceControlTemplate(
            voiceControlStates: [listeningState, thinkingState, speakingState]
        )

        voiceControlTemplate = template
        activeVoiceStateID = VoiceStateID.listening

        presentVoiceTemplate(template)

        controller.startVoiceSession(
            targetThreadID: targetThreadID,
            forceTarget: forceTarget,
            createNewThread: createNewThread,
            source: "carplay"
        )
    }

    private func presentVoiceTemplate(_ template: CPVoiceControlTemplate) {
        guard let interfaceController else { return }

        if interfaceController.presentedTemplate != nil {
            interfaceController.dismissTemplate(animated: false) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.performPresentVoiceTemplate(template)
                }
            }
        } else {
            performPresentVoiceTemplate(template)
        }
    }

    private func performPresentVoiceTemplate(_ template: CPVoiceControlTemplate) {
        guard voiceControlTemplate === template else { return }
        interfaceController?.presentTemplate(template, animated: true) { [weak self] success, _ in
            Task { @MainActor [weak self] in
                guard let self, self.voiceControlTemplate === template else { return }
                self.isVoiceControlPresented = success
                if success {
                    self.syncVoiceControlTemplate()
                } else {
                    self.voiceControlTemplate = nil
                    self.activeVoiceStateID = nil
                }
            }
        }
    }

    private func syncVoiceControlTemplate() {
        guard isVoiceControlPresented, let template = voiceControlTemplate else { return }

        let desiredState: String?
        if controller.isListening {
            desiredState = VoiceStateID.listening
        } else if controller.isBusy {
            desiredState = VoiceStateID.thinking
        } else if controller.isSpeaking {
            desiredState = VoiceStateID.speaking
        } else {
            desiredState = nil
        }

        if let desiredState {
            if desiredState != activeVoiceStateID {
                activeVoiceStateID = desiredState
                template.activateVoiceControlState(withIdentifier: desiredState)
            }
        } else {
            isVoiceControlPresented = false
            voiceControlTemplate = nil
            activeVoiceStateID = nil
            interfaceController?.dismissTemplate(animated: true) { _, _ in }
        }
    }

    private func dismissModalIfPresent() {
        guard let interfaceController, interfaceController.presentedTemplate != nil else { return }
        isVoiceControlPresented = false
        voiceControlTemplate = nil
        activeVoiceStateID = nil
        interfaceController.dismissTemplate(animated: true) { _, _ in }
    }

    // MARK: - Helpers

    private func checkAndSpeakMacStatus() async {
        guard controller.isMacPaired else {
            controller.readAloud("Mac Superdive isn't paired yet. Pair your Mac in Settings on iPhone.")
            return
        }
        await controller.refreshMacStatus()
        guard let status = controller.macStatus else {
            let message = controller.macError ?? "Could not reach your Mac."
            controller.readAloud(message)
            return
        }
        let name = status.machineName.isEmpty ? "Your Mac" : status.machineName
        var parts = ["\(name) is \(status.state)."]
        if let app = status.frontmostApp?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            parts.append("Frontmost app is \(app).")
        }
        if let review = status.pendingReview {
            parts.append("Review waiting: \(review.summary).")
        }
        controller.readAloud(parts.joined(separator: " "))
    }

    private func macQuickDetail() -> String {
        guard controller.isMacPaired else { return "Not paired" }
        if let status = controller.macStatus {
            if let app = status.frontmostApp, !app.isEmpty {
                return "\(formattedStatus(status.state)) · \(app)"
            }
            return formattedStatus(status.state)
        }
        return controller.macConnected ? "Connected" : "Tap to refresh"
    }

    private func lastReplyPreview() -> String? {
        if let reply = controller.history.first?.reply.trimmingCharacters(in: .whitespacesAndNewlines),
           !reply.isEmpty {
            return reply
        }
        let sub = controller.subtitleText.trimmingCharacters(in: .whitespacesAndNewlines)
        return sub.isEmpty ? nil : sub
    }

    private func connectionOverviewText() -> String {
        switch (controller.isMacPaired, controller.isT3Paired) {
        case (true, true): return "Mac & T3 Code paired"
        case (true, false): return "Mac paired"
        case (false, true): return "T3 Code paired"
        case (false, false): return "Pair Mac or T3 Code on iPhone"
        }
    }

    private func threadDetailSubtitle(for thread: T3CodeThread) -> String {
        var parts = [formattedStatus(thread.status)]
        if let project = controller.projectName(for: thread), !project.isEmpty {
            parts.append(project)
        }
        return parts.joined(separator: " · ")
    }

    private func formattedStatus(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Idle" }
        return trimmed.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func threadSymbolName(for rawStatus: String) -> String {
        switch rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "working", "active", "streaming", "in_progress", "executing":
            return "bolt.circle.fill"
        case "waiting", "pending", "queued", "review", "confirming", "needs_input":
            return "clock.fill"
        case "error", "failed", "crashed":
            return "exclamationmark.triangle.fill"
        default:
            return "terminal"
        }
    }

    /// Enforces CarPlay's `maximumSectionCount` and `maximumItemCount` limits so lists never exceed
    /// head-unit constraints even under restricted driving templates.
    private func cappedSections(_ sections: [CPListSection]) -> [CPListSection] {
        let maxSections = max(1, Int(CPListTemplate.maximumSectionCount))
        let maxItems = max(1, Int(CPListTemplate.maximumItemCount))
        var remaining = maxItems
        var result: [CPListSection] = []

        for section in sections.prefix(maxSections) {
            guard remaining > 0 else { break }
            let items = Array(section.items.prefix(remaining))
            guard !items.isEmpty else { continue }
            remaining -= items.count
            result.append(
                CPListSection(items: items, header: section.header, sectionIndexTitle: section.sectionIndexTitle)
            )
        }
        return result
    }

    private func symbolImage(_ systemName: String) -> UIImage? {
        UIImage(systemName: systemName)
    }

    /// Renders an SF Symbol cleanly within CarPlay's 150×150 pt `CPVoiceControlState` image budget.
    private func voiceStateImage(_ systemName: String, tint: UIColor) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: 72, weight: .semibold)
        return UIImage(systemName: systemName, withConfiguration: config)?
            .withTintColor(tint, renderingMode: .alwaysOriginal)
    }
}
