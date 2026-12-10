import ComposableArchitecture
import Foundation

extension HomeFeature {
  var builtBody: some Reducer<State, Action> {
    bodyCache.noteBuilt()
    let full = fullBody
    let sessions = detailSessionsCore
    return Reduce { state, action in
      let isFastStreamAction: Bool = switch action {
      case let .serverEvent(.contentBatch(sessionID, events)):
        state.activeSessionIDs.contains(sessionID)
          || !events.contains { if case .stepStarted = $0 { true } else { false } }
      case .serverEvent(.messageInvalidated),
           .transcriptPrefetched,
           .cachedTranscriptRefreshed:
        true
      case .sessionDetail(.presented(.contentBatch)),
           .sessionDetail(.presented(.familyRunStateChanged)):
        state.sessionDetail != nil
      default:
        false
      }
      var effect = isFastStreamAction
        ? sessions._reduce(into: &state, action: action)
        : full._reduce(into: &state, action: action)
      // The fast path skips the watches below it, the followed run's too.
      if isFastStreamAction, state.streamMovesSessionActivity(action) {
        effect = .merge(effect, syncSessionActivity(&state))
      }
      // Unread or waiting work arriving, by whatever action (a failed
      // receipt included), ends an All Caught Up finish: its `.success` and
      // rest are cancelled, and clearing that work never replays it.
      guard state.catchUpState.justFinished, !state.catchUpSessions.isEmpty else { return effect }
      return .merge(effect, .send(.catchUp(.workArrived)))
    }
  }

  var fullBody: some Reducer<State, Action> {
    let inner = CombineReducers { homeReducers }
    return Reduce { state, action in
      let oldSettingsShown = state.isSettingsShown
      let oldSearch = state.search
      let oldTranscriptCover = state.transcriptCoverIsStale
      let oldPollingPause = state.pollingPauseIsStale
      let oldStreamFocus = state.streamFocusSessionIDs

      var effect = inner._reduce(into: &state, action: action)
      if oldSettingsShown != state.isSettingsShown, state.closesWhatsNew {
        effect = effect.merge(with: .send(.whatsNew(.closed)))
      }
      if oldSearch != state.search {
        effect = effect.merge(with: sessionSearchChanged(&state))
      }
      if oldTranscriptCover != state.transcriptCoverIsStale {
        state.syncTranscriptCover()
      }
      if oldPollingPause != state.pollingPauseIsStale {
        effect = effect.merge(with: state.syncPollingPause())
      }
      if oldStreamFocus != state.streamFocusSessionIDs {
        eventStreamFocus.publish(sceneWindow.id, state.streamFocusSessionIDs)
      }
      return effect
    }
  }

  @ReducerBuilder<State, Action>
  var homeReducers: some Reducer<State, Action> {
#if !APP_STORE
    let tracesFeature = TraceUploadsFeature()
#endif
    let whatsNewFeature = WhatsNewFeature()
    let detail = detailReducer
    BindingReducer()
#if !APP_STORE
    Scope(\.traces, action: \.traces) { tracesFeature }
#endif
    Scope(\.feedback, action: \.feedback) { FeedbackFeature() }
    Scope(\.whatsNew, action: \.whatsNew) {
      whatsNewFeature
    }

    // Save the outgoing member before the presented reducer selects another
    // one. Drawer navigation instead saves in makeDetail/makeDraft.
    Reduce { state, action in
      if case .sessionDetail(.presented(.familyPicked)) = action { state.rememberSession() }
      return .none
    }

    // In-App Notices follow Home's live state, never the push.
    Reduce { state, action in
      let oldNoticeInput = noticeInput(state)
      let oldViewing = state.viewing
      let oldAttention = state.attentionSessionIDs
      let oldBadge = state.appBadgePublication

      var effect = detail._reduce(into: &state, action: action)
      let newNoticeInput = noticeInput(state)
      if oldNoticeInput != newNoticeInput {
        effect = effect.merge(with: inAppNoticeSignalChanged(from: oldNoticeInput, to: newNoticeInput, state: &state))
      }
      if oldViewing != state.viewing {
        let threads = state.viewedNotificationThreads
        if !threads.isEmpty {
          let deliveredNotifications = deliveredNotifications
          effect = effect.merge(with: .run { _ in await deliveredNotifications.removeAll(threads) })
        }
      }
      if oldAttention != state.attentionSessionIDs {
        let answered = oldAttention.subtracting(state.attentionSessionIDs)
        if !answered.isEmpty, state.isConnected {
          let deliveredNotifications = deliveredNotifications
          effect = effect.merge(with: .run { _ in await deliveredNotifications.removeNeedsInput(answered) })
        }
      }
      if oldBadge != state.appBadgePublication {
        let next = state.appBadgePublication.ledger
        if next != oldBadge.ledger {
          effect = effect.merge(with: publishAppBadge(state, ledger: next))
        }
      }
      return effect
    }

    // Whatever replaced the detail an uncached tap's read belongs to (New
    // Session, a voice draft, Catch Up, a deletion, another tap) ends it.
    Reduce<State, Action> { state, _ in
      guard let fetch = state.selectedTranscriptFetch, fetch.transition != state.detailGeneration else { return .none }
      state.selectedTranscriptFetch = nil
      return .cancel(id: CancelID.selectedTranscript)
    }

    // The pairing's drawer opens only over the bare draft it was asked on:
    // after any action that navigates or presents anything, it's dropped.
    Reduce<State, Action> { state, _ in
      guard state.drawerOpenRequest != nil, !state.opensDrawerForPairing else { return .none }
      AppLog.app.info("paired computer drawer open dropped")
      state.drawerOpenRequest = nil
      return .none
    }

    // The label steps aside for the drawer, Settings, Catch Up, and the
    // session it names once that's on screen.
    Reduce<State, Action> { state, _ in
      guard var notice = state.inAppNotice else { return .none }
      if state.isDrawerOpen || state.isSettingsShown || state.catchUp != nil {
        state.inAppNotice = nil
        return .cancel(id: CancelID.inAppNotice)
      }
      let openIDs = state.openSessionIDs
      guard notice.events.contains(where: { openIDs.contains($0.sessionID) }) else { return .none }
      notice.events.removeAll { openIDs.contains($0.sessionID) }
      state.inAppNotice = notice.events.isEmpty ? nil : notice
      return notice.events.isEmpty ? .cancel(id: CancelID.inAppNotice) : .none
    }

    // Absorbing shared files is a pure state change; start their uploads here.
    Reduce<State, Action> { state, _ in
      guard state.sessionDetail?.unstartedUploadIDs.isEmpty == false else { return .none }
      return .send(.sessionDetail(.presented(.queuedUploadsStarted)))
    }

    Reduce { state, action in
      // Only list and attention changes move the stack; skip the transcript's
      // own high-frequency traffic and actions that already maintain `catchUp`
      // or only update the transcript cache.
      switch action {
      case .sessionDetail, .subagentStack,
           .serverEvent(.contentBatch), .serverEvent(.messageInvalidated),
           .catchUp,
           .transcriptPrefetched, .cachedTranscriptRefreshed, .selectedTranscriptResponse,
           .viewAcknowledged, .feedback:
        return .none
#if !APP_STORE
      case .traces:
        return .none
#endif
      default: break
      }
      let front = state.catchUp?.queue.first
      state.reconcileCatchUp()
      guard state.catchUp?.queue.first != front, let openedID = state.catchUp?.queue.first else { return .none }
      return cancelBackgroundTranscriptReads(&state, including: [openedID])
    }
  }

  /// `detailChain`, and what the share sheet hands over or is offered.
  /// (Its own chain: one more modifier on `detailChain` is past what the
  /// type checker takes in reasonable time.)
  var detailReducer: some Reducer<State, Action> {
    let chain = detailChain
    return Reduce { state, action in
      let oldShareTargets = state.shareTargetsPublication
      let oldHasSharedSend = state.sessionDetail?.sharedSend != nil

      var effect: Effect<Action>
      // A popped subagent's view stays in SessionPageStack for its exit
      // animation, and async UI callbacks or queued forwards can land after
      // its state has left subagentStack. Drop them before `.forEach`.
      if case let .subagentStack(.element(id, _)) = action, state.subagentStack[id: id] == nil {
        effect = .none
      } else if case .sessionDetail = action, state.sessionDetail == nil {
        effect = .none
      } else {
        effect = chain._reduce(into: &state, action: action)
      }
      if oldShareTargets != state.shareTargetsPublication, state.hasConnected {
        shareInbox.publishTargets(state.shareTargetsPublication)
      }
      let newHasSharedSend = state.sessionDetail?.sharedSend != nil
      if oldHasSharedSend != newHasSharedSend, newHasSharedSend {
        effect = effect.merge(with: .send(.sessionDetail(.presented(.sharedSendRequested))))
      }
      return effect
    }
  }

  /// Home's own actions, the open session's, and what follows the open
  /// session (its page, call, recording, and what Home publishes).
  var detailChain: some Reducer<State, Action> {
    let sessions = detailSessions
    return Reduce { state, action in
      let oldPlacement = state.sessionDetail?.voice?.placement
      let oldVoiceCall = state.sessionDetail?.voice.map(VoiceLiveActivity.Call.init)
      let oldSystemPub = state.systemPublication
      let oldBoardInput = state.voiceSessionBoardInput
      let oldRecording = DictationLiveActivity.recording(in: state.recordingDetail)
      let oldActivityRun = state.sessionActivityRun
      let oldIndicators: [String: State.Indicator] = LabMarks.isEnabled ? state.sessionIndicators : [:]

      var effect = sessions._reduce(into: &state, action: action)
      let newPlacement = state.sessionDetail?.voice?.placement
      if oldPlacement != newPlacement, let old = oldPlacement, let new = newPlacement,
         old.target != new.target || !new.abandonedCallIDs.isEmpty {
        effect = effect.merge(with: .send(.sessionDetail(.presented(.voice(.presented(.targetChanged))))))
      }
      let newVoiceCall = state.sessionDetail?.voice.map(VoiceLiveActivity.Call.init)
      if oldVoiceCall != newVoiceCall {
        let content = VoiceLiveActivity.content(for: newVoiceCall, previous: state.voiceCallActivity, now: now)
        if content != state.voiceCallActivity {
          state.voiceCallActivity = content
          let attributes = newVoiceCall.map(VoiceLiveActivity.attributes)
          let voiceLiveActivity = voiceLiveActivity
          effect = effect.merge(with: .run { _ in await voiceLiveActivity.update(content, attributes) })
        }
      }
      if oldSystemPub != state.systemPublication {
        publishToSystem(state)
      }
      if oldBoardInput != state.voiceSessionBoardInput {
        voiceSessionBoard.publish(state.voiceSessionBoard)
      }
      let newRecording = DictationLiveActivity.recording(in: state.recordingDetail)
      if oldRecording != newRecording {
        let content = DictationLiveActivity.content(for: newRecording, previous: state.dictationActivity, now: now)
        if content != state.dictationActivity {
          state.dictationActivity = content
          let attributes = newRecording.map { DictationActivityAttributes(serverID: $0.serverID) }
          let dictationLiveActivity = dictationLiveActivity
          effect = effect.merge(with: .run { _ in await dictationLiveActivity.update(content, attributes) })
        }
      }
      if oldActivityRun != state.sessionActivityRun {
        effect = effect.merge(with: syncSessionActivity(&state))
      }
      let newIndicators: [String: State.Indicator] = LabMarks.isEnabled ? state.sessionIndicators : [:]
      if oldIndicators != newIndicators {
        for (sessionID, indicator) in newIndicators where oldIndicators[sessionID] != indicator {
          LabMarks.mark("indicator:\(indicator.labMarkName)", sessionID: sessionID)
        }
      }
      return effect
    }
  }

  var detailSessionsCore: some Reducer<State, Action> {
    let catchUp = CatchUpFeature()
    let settings = HomeSettingsFeature()
    let notifications = HomeNotificationsFeature()
    let connection = HomeConnectionFeature()
    let session = SessionFeature(bodyCache: bodyCache.session)
    let onboarding = OnboardingPlaygroundFeature()
    let inboxSidebar = InboxSidebarFeature()
    return CombineReducers {
      Scope(\.catchUpState, action: \.catchUp) {
        catchUp
      }
      // Home first coordinates against the previous child state (permission
      // changes and connection recovery), then the children settle that action.
      Reduce(core)
      Scope(\.settings, action: \.settings) { settings }
      Scope(\.notifications, action: \.notifications) { notifications }
      Scope(\.inboxSidebar, action: \.inboxSidebar) { inboxSidebar }
      Scope(\.connection, action: \.connection) { connection }
    }
    .ifLet(\.$sessionDetail, action: \.sessionDetail) {
      session
    }
    .ifLet(\.$onboardingPlayground, action: \.onboardingPlayground) {
      onboarding
    }
    .ifLet(\.$welcome, action: \.welcome) {
      WelcomeFeature()
    }
    .forEach(\.subagentStack, action: \.subagentStack) {
      session
    }
  }

  /// Home's own actions, the open session and its pushed subagents, and the
  /// pages and recordings those take with them when they go.
  var detailSessions: some Reducer<State, Action> {
    let core = detailSessionsCore
    return Reduce { state, action in
      let oldLeftovers: [Int: StackLeftovers] = state.subagentStack.isEmpty
        ? [:]
        : Dictionary(uniqueKeysWithValues: state.subagentStack.map { ($0.id, StackLeftovers($0)) })
      let oldVisibleScreen = state.visibleScreen
      let oldBrowserPageID = state.sessionDetail?.browser.pageID
      let wasInFlight = state.isInitialTranscriptInFlight

      var effect = core._reduce(into: &state, action: action)
      let newLeftovers: [Int: StackLeftovers] = state.subagentStack.isEmpty
        ? [:]
        : Dictionary(uniqueKeysWithValues: state.subagentStack.map { ($0.id, StackLeftovers($0)) })
      if oldLeftovers != newLeftovers {
        let remaining = Set(state.subagentStack.ids)
        let gone = oldLeftovers.filter { !remaining.contains($0.key) }.map(\.value)
        if !gone.isEmpty {
          let dictation = dictation
          effect = effect.merge(with: .merge(
            gone.compactMap(\.pageID).map { discardPage($0) } + gone.compactMap(\.livePress).map { press -> Effect<Action> in
              .run { _ in await dictation.cancel(press) }
            }
          ))
        }
      }
      if oldVisibleScreen != state.visibleScreen, let id = oldVisibleScreen.navigationID {
        if oldVisibleScreen.stackDepth > 0 {
          if state.subagentStack[id: id]?.linkProbe != nil {
            effect = effect.merge(with: .send(.subagentStack(.element(id: id, action: .visibleScreenChanged))))
          }
        } else if state.sessionDetail?.navigationID == id, state.sessionDetail?.linkProbe != nil {
          effect = effect.merge(with: .send(.sessionDetail(.presented(.visibleScreenChanged))))
        }
      }
      if oldBrowserPageID != state.sessionDetail?.browser.pageID, let old = oldBrowserPageID {
        effect = effect.merge(with: discardPage(old))
      }
      if wasInFlight != state.isInitialTranscriptInFlight, wasInFlight, !state.isInitialTranscriptInFlight {
        effect = effect.merge(with: settleForegroundTranscriptLoad(&state))
      }
      return effect
    }
  }
}
