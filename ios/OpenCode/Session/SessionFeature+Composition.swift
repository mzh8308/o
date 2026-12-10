import ComposableArchitecture
import Foundation

extension SessionFeature {
  nonisolated enum CancelID: Hashable, Sendable { case universalLink, models, requests, inbox, inboxFetch, promptEcho, requestsRetry, requestsChanged, freshness, watchdog, earlierHistory, familyRefresh, shells, jobs, revert, interrupt(Int), interruptSettle(Int), runEndCheck(Int), strandedSteer(Int), backgroundHint, moveToBackground, viewReceipt, resyncDelay, resyncMinimum, voiceExit, voiceViewing, autocompleteCatalog, autocompleteCommands, autocompleteFiles, autocompleteSessions, autocompleteAutoRun, autocompleteCommand, autocompleteCommandWait, agents, missingFolderMove, windowReset }

  final class BodyCache: @unchecked Sendable {
    var reduce: ((inout State, Action) -> Effect<Action>)?
    private(set) var buildCount = 0

    func noteBuilt() { buildCount += 1 }
  }

  @ReducerBuilder<State, Action>
  var sessionReducers: some Reducer<State, Action> {
    let browser = BrowserFeature()
    let dictation = DictationFeature()
    let requestDock = RequestDockFeature()
    let composerAttachments = ComposerAttachmentsFeature()
    let core = coreChain
    BindingReducer()

    Scope(\.browser, action: \.browser) {
      browser
    }

    Scope(\.dictation, action: \.dictation) {
      dictation
    }

    Scope(\.requestDock, action: \.requestDock) {
      requestDock
    }

    Scope(\.composerAttachments, action: \.composerAttachments) {
      composerAttachments
    }

    Reduce { state, action in
      switch action {
      case .shellOutput where state.shellOutput == nil,
           .sessionSheet where state.sessionSheet == nil,
           .folderBrowser where state.folderBrowser == nil,
           .sessionMedia where state.sessionMedia == nil,
           .voice where state.voice == nil:
        return .none
      default:
        return core._reduce(into: &state, action: action)
      }
    }
  }

  var builtBody: some Reducer<State, Action> {
    bodyCache.noteBuilt()
    let full = fullBody
    let stream = streamChain
    return Reduce { state, action in
      switch action {
      case .contentBatch, .familyRunStateChanged:
        return stream._reduce(into: &state, action: action)
      default:
        return full._reduce(into: &state, action: action)
      }
    }
  }

  var fullBody: some Reducer<State, Action> {
    let inner = CombineReducers { sessionReducers }
    return Reduce { state, action in
      let oldAnswerContext = state.answerContext
      let oldRetiresStarters = state.composingRetiresStarterPrompts
      let oldPersistedComposer = state.persistedComposerWatch
      let oldPersistedSession = state.persistedSessionWatch
      let oldAdmittedVoice = state.voice?.admittedPromptIDs ?? []
      let oldVoiceNeedsInput: Bool? = if let voice = state.voice, voice.target.sessionID == state.session?.id {
        state.hasPendingRequests
      } else {
        nil
      }
      let oldVoiceCompaction = state.voiceCompaction
      let oldVoiceViewing: VoiceViewingPage?? = if let voice = state.voice, voice.target.sessionID == state.session?.id {
        .some(state.browser.viewing)
      } else {
        nil
      }
      let oldSendModel = state.sendModel
      let oldVoiceSessionName = VoiceSessionName(sessionID: state.voice?.target.sessionID, title: state.voice?.sessionTitle)

      var effect = inner._reduce(into: &state, action: action)
      if oldAnswerContext != state.answerContext {
        effect = effect.merge(with: reconcileAnswering(from: oldAnswerContext, in: &state))
      }
      if oldRetiresStarters != state.composingRetiresStarterPrompts, state.composingRetiresStarterPrompts {
        state.starterPrompts = []
      }
      if oldPersistedComposer != state.persistedComposerWatch {
        effect = effect.merge(with: reconcilePersistedComposer(from: oldPersistedComposer, in: &state))
      }
      if oldPersistedSession != state.persistedSessionWatch {
        effect = effect.merge(with: reconcilePersistedSession(from: oldPersistedSession, in: &state))
      }
      let newAdmittedVoice = state.voice?.admittedPromptIDs ?? []
      if oldAdmittedVoice != newAdmittedVoice,
         let session = state.session, state.voice?.target.sessionID == session.id {
        effect = effect.merge(with: .merge(.send(.refreshRequested(.runState)), watchdog(&state)))
      }
      let newVoiceNeedsInput: Bool? = if let voice = state.voice, voice.target.sessionID == state.session?.id {
        state.hasPendingRequests
      } else {
        nil
      }
      if oldVoiceNeedsInput != newVoiceNeedsInput {
        let needsInput = state.hasPendingRequests
        state.voice?.targetNeedsInput = needsInput
      }
      if oldVoiceCompaction != state.voiceCompaction, let mark = state.voiceCompaction {
        effect = effect.merge(with: .send(.voice(.presented(.compactionObserved(mark)))))
      }
      let newVoiceViewing: VoiceViewingPage?? = if let voice = state.voice, voice.target.sessionID == state.session?.id {
        .some(state.browser.viewing)
      } else {
        nil
      }
      if oldVoiceViewing != newVoiceViewing {
        if let voice = state.voice {
          if voice.viewing != state.browser.viewing {
            let page = state.browser.viewing
            let clock = clock
            effect = effect.merge(with: .run { send in
              try await clock.sleep(for: .milliseconds(600))
              await send(.voice(.presented(.viewingChanged(page))))
            }
            .cancellable(id: CancelID.voiceViewing, cancelInFlight: true))
          }
        } else {
          effect = effect.merge(with: .cancel(id: CancelID.voiceViewing))
        }
      }
      if oldSendModel != state.sendModel {
        state.syncVoiceModel()
        let model = state.pendingModel
        state.sessionSheet?.pendingModel = model
      }
      let newVoiceSessionName = VoiceSessionName(sessionID: state.voice?.target.sessionID, title: state.voice?.sessionTitle)
      if oldVoiceSessionName != newVoiceSessionName,
         let sessionID = state.voice?.target.sessionID,
         oldVoiceSessionName.sessionID == sessionID,
         let title = state.voice?.sessionTitle,
         oldVoiceSessionName.title != title {
        effect = effect.merge(with: .send(.voice(.presented(.sessionRenamed(title)))))
      }
      return effect
    }
  }

  /// One function per run of cases, tried in this order: a single closure of
  /// every case took the type checker about a minute. A helper that doesn't
  /// take the action sets `passes`, and the next runs after it returns. Had
  /// each helper's `default` call the next, an action late in the chain held
  /// all their unoptimized frames at once and overflowed a phone's 1 MB main
  /// thread in Debug (`SessionFeatureStackBudgetTests`).
  static let coreSteps: [(SessionFeature) -> (inout State, Action, inout Bool) -> Effect<Action>] = [
    reduceCallAndBindings, reduceStream, reducePendingInputs, reduceSending, reduceDictation,
    reduceRunLifecycle, reduceModelsAndFamily, reduceBrowserAndBackgroundWork, reduceAttachments,
    reduceRequests, reduceSessionMedia, reduceHistory,
  ]

  func reduceCore(_ state: inout State, _ action: Action) -> Effect<Action> {
    for step in Self.coreSteps {
      var passes = false
      let effect = step(self)(&state, action, &passes)
      if !passes { return effect }
    }
    return .none
  }

  var coreReducers: some Reducer<State, Action> {
    Reduce { state, action in
      let oldForegroundWork: State.ForegroundWork? = state.offersManualMoveToBackground ? state.foregroundWork : nil
      let oldRunWorkGeneration = state.runWorkGeneration
      let oldWorkingRunSignal = state.workingRunSignal

      var effect = reduceCore(&state, action)
      let newForegroundWork: State.ForegroundWork? = state.offersManualMoveToBackground ? state.foregroundWork : nil
      if oldForegroundWork != newForegroundWork {
        effect = effect.merge(with: scheduleBackgroundHint(&state))
      }
      if oldRunWorkGeneration != state.runWorkGeneration {
        effect = effect.merge(with: .merge(
          .cancel(id: CancelID.interrupt(oldRunWorkGeneration)),
          .cancel(id: CancelID.interruptSettle(oldRunWorkGeneration)),
          .cancel(id: CancelID.runEndCheck(oldRunWorkGeneration)),
          .cancel(id: CancelID.strandedSteer(oldRunWorkGeneration))
        ))
      }
      if oldWorkingRunSignal != state.workingRunSignal {
        let new = state.workingRunSignal
        let finale = state.workingRun.finale
        state.updateWorkingRun(from: oldWorkingRunSignal)
        let next: WorkingRun.Finale? = state.workingRun.finale
        var event: String?
        if new.isRunning != oldWorkingRunSignal.isRunning {
          if new.isRunning {
            event = "start"
          } else if let next, next != finale {
            event = next.kind == .pending ? "pending" : "finale"
          } else {
            event = "end"
          }
        } else if let next, next != finale, finale?.kind == .pending {
          event = "finale"
        }
        if let event { LabMarks.mark("working_run:" + event, sessionID: new.sessionID) }
      }
      return effect
    }
  }

  var streamChain: some Reducer<State, Action> {
    let core = coreReducers
    return Reduce { state, action in
      let oldQueuedPickDue = state.queuedPickDue
      let oldQueuedAgentPickDue = state.queuedAgentPickDue
      let oldTimedReadCadence = state.timedReadCadence

      var effect = core._reduce(into: &state, action: action)
      if oldQueuedPickDue != state.queuedPickDue {
        effect = effect.merge(with: applyDueModelPick(&state))
      }
      if oldQueuedAgentPickDue != state.queuedAgentPickDue {
        effect = effect.merge(with: applyDueAgentPick(&state))
      }
      let newTimedReadCadence = state.timedReadCadence
      if oldTimedReadCadence != newTimedReadCadence {
        effect = effect.merge(with: .merge(
          oldTimedReadCadence.pendingWork != newTimedReadCadence.pendingWork ? retunePendingWork(&state) : .none,
          oldTimedReadCadence.watchdog != newTimedReadCadence.watchdog && state.watchdogSchedule != nil ? watchdog(&state) : .none
        ))
      }
      return effect
    }
  }

  var coreChain: some Reducer<State, Action> {
    let shellOutput = ShellOutputFeature()
    let sessionSheet = SessionSheetFeature()
    let folderBrowser = FolderBrowserFeature()
    let sessionMedia = SessionMediaFeature()
    let voice = VoiceFeature()
    return streamChain
    .ifLet(\.$shellOutput, action: \.shellOutput) {
      shellOutput
    }
    // Plain optional `.ifLet` (not `\.$sessionSheet`): `sessionSheet` runs
    // header `…` menu actions and confirmations while the sheet is closed and
    // keeps in-flight fork/export work alive across sheet dismissal.
    .ifLet(\.sessionSheet, action: \.sessionSheet) {
      sessionSheet
    }
    .ifLet(\.$folderBrowser, action: \.folderBrowser) {
      folderBrowser
    }
    .ifLet(\.$sessionMedia, action: \.sessionMedia) {
      sessionMedia
    }
    .ifLet(\.$voice, action: \.voice) {
      voice
    }
  }
}

extension SessionFeature.State {
  /// What the composer's chrome needs from the draft (`draftShape`): it
  /// changes as the first character comes or the last one goes, not on
  /// every keystroke.
  nonisolated struct DraftShape: Equatable, Sendable {
    var isEmpty = true
    /// Something besides whitespace: there's text to send.
    var hasText = false

    init() {}

    init(_ draft: String) {
      isEmpty = draft.isEmpty
      hasText = draft.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }
  }
}

