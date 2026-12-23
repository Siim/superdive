# How each claim is proven

This page lists what Superdive does, and for each thing how we know. It also says what nobody has checked yet.

## Compared with Skydive

Superdive is an open-source app in the spirit of OpenAI's Skydive. The Skydive features it was built to match are listed in [issue #33](https://github.com/Siim/superdive/issues/33) and the issues it names (#22 to #31): talking and typing, seeing the screen, clicking and typing for you, handing control back when you touch the mouse, asking before risky steps, teaching on the screen, and remembering what you just did.

- **The project has no test of the two side by side,** and no measurement of Skydive. So this page doesn't say which one is faster or better.
- **Superdive also does things that weren't on the list:** speech and vision on your Mac, [background mode](background-mode.md), dictation, sound triggers, web pages, sound, windows, calendar, tasks for later, hidden apps and coding agents. That says nothing about whether Skydive has them.

## How to read this page

- **Test** means an automated test with that name in the `Tests` folder. The tests run on every pull request and every push to `main`. The screen, the apps, the microphone and the models' answers are made up in them. So a test shows what Superdive decides, not what a real app or a real model does.
- **The phone app,** [Superdive Car](../SuperdiveCar/README.md), is built and tested on every pull request and every push to `main` too. Its own tests (`SuperdiveCar/Tests`) run in the iPhone simulator.
- **Live** means it was run on a real Mac. The date and the commit are given, and the Mac where it was written down. A live result belongs to that commit only.
- A live check that can't run (no Brain signed in, locked screen, missing permission or app) shows as skipped or as failed, with the reason. Only a check reported as passed counts. One suite is an exception: see [Voice](#voice).
- What no test and no live run covers is under [Not proven yet](#not-proven-yet).

To run one suite, use its name: `swift test --filter SpeechGateTests`.

## On a quiet Mac and on a loaded one

Speed and test results are given for a quiet Mac and for a heavily loaded one. A Mac is often busy with something else, and everything then takes longer. `scripts/with-load.sh` runs a command under a load that is the same every time: two busy workers for each core, each going through 64 MB of memory over and over. The load starts 3 seconds before the command and ends with it.

```sh
scripts/with-load.sh swift test
scripts/with-load.sh superdive bench --click off
```

All tests of 0.3.0, three times each way, on 23 December 2026, commit `d86dfb4`, Apple M3 Max with 36 GB, macOS 27.0.1. Nothing failed:

| Tests | Quiet Mac | Loaded Mac |
|---|---|---|
| 2,163 of the core | passed 3 of 3 times, in 13 to 14 s | passed 3 of 3 times, in 33, 177 and 838 s |
| 1,942 of the Mac app | passed 3 of 3 times, in 39 s | passed 3 of 3 times, in 43 to 45 s |

Other programs were building on that Mac too. Only the first quiet run started on a quiet Mac, with a load average of 8. The other two started at 37 and 13, and took as long as the first. The slowest loaded run had more than the usual load: its load average went up to 252.

What Jev gets right is measured both ways too, see [What Jev gets right](#what-jev-gets-right). The older results on this page don't say how busy the Mac was.

## Proven by a test

### Talking and typing

| What Superdive does | Test |
|---|---|
| The open mic stays shut for a quiet room, a hum and keyboard clicks. It opens when you speak, sends the 0.4 seconds before your first word too, and closes 2 seconds after you stop | `SpeechGateTests`: `noiseNeverOpensTheGate`, `speechOpensWithinTheOnsetAndSendsThePreRollFirst`, `theGateHangsTwoSecondsAfterTheLastSpeechThenCloses` |
| A sentence Jev judges to be for someone else isn't run | `SpokenRouterTests`: `speechToSomeoneElseNeverRuns` |
| Without a Jev key, what people in the room say isn't run ([what still is](user-guide.md#what-the-open-mic-takes-as-yours)) | `SpokenRouterTests`: `withoutAJevKeyNothingSaidInTheRoomRuns` |
| Jev is told when you are on a call, also when the call app is behind another. During a task it may be less sure that you meant Superdive, but not on a call | `AddressingTests`: `callAppsHaveTheirOwnBar`, `aCallBehindTheFrontAppCountsToo`, `followUpsWhileATaskRunsClearALowerBar` |
| A bare "resume" or "go ahead" to a paused task needs more on a call or right after talk in the room | `AddressingTests`: `aBareResumeHasBarsOfItsOwnAndNeedsMoreAmidSideTalk` |
| With the open mic, Talk mutes and unmutes. It never stops a task | `VoiceRoutingTests`: `talkMutesTheOpenMicAndNeverStopsATask` |
| In push to talk, holding Talk for more than 0.4 seconds sends when you let go. A short tap doesn't | `VoiceRoutingTests`: `aPressHeldPastTheThresholdSendsOnReleaseAndATapDoesnt` |
| A request said with Talk doesn't run when a part of it is missing, as after a lost connection. What was heard comes back | `OpenMicListenerTests`: `aHeldRequestWithAHoleInItComesBackInsteadOfRunning`, `aPartThatNeverShowedIsMissingToo` |
| In wake phrase mode, a request needs the phrase | `VoiceRoutingTests`: `theWakePhraseIsRequiredAndStripped` |
| Locking the Mac or letting it sleep stops the microphone. Unlocking doesn't open it | `VoiceRoutingTests`: `lockAndSleepStopTheMicButUnlockNeverOpensIt` |
| Changing between voice and typing keeps your words, and a click on the meter sends them | `OpenMicHUDTests`: `voiceToTypingKeepsWhatWasSaid`, `typingToVoiceKeepsTheDraftAndOpensTheMic`, `theMeterStopsListeningAndSends` |
| A sentence that repeats Superdive's own spoken reply doesn't count as you | `VoiceBargeInPolicyTests`: `ignoresSelfEchoOfSuperdivesOwnSpokenReply` |
| A card goes ahead by voice only on its own words. Payments, calls, deleting several items, sensitive apps and data, and steps you didn't ask for need a click | `SpokenReviewTests`: `onlyTheCardsOwnWordsGoAhead`, `noneOfTwoHundredOtherSentencesGoesAheadOnAnyCard`, `whatCantBeTakenBackNeedsAClick` |
| Changing dictated text replaces only that text. If Superdive isn't sure what is selected, it presses nothing | `DictationEditingTests`: `exactlyTheDictatedTextIsReplacedAndNothingAroundIt`, `noKeyIsPressedOnADoubt` |
| Dictation never goes into a password field | `LocalSpeechAndDictationTests`: `dictationNeverGoesIntoAPasswordField` |
| Simple commands run without the Brain, in English and Estonian | `PilotTests`: `grammarClickFiresOnceAtTheSnappedElement`; `GrammarTests`: `estonianFastPathsAndSpokenDigits` |

### Seeing the screen

| What Superdive does | Test |
|---|---|
| Finds a control in the picture and clicks the real control at that place. For a small one it looks again at a closer picture, and it tells lookalikes apart | `PilotTests`: `grammarClickFiresOnceAtTheSnappedElement`, `refinesATinyBoxOnACrop`, `lookalikesArePickedAndMustContainTheBox` |
| May find a harmless control by its label on the Mac itself, without asking Jev | `Tier0OCRGroundingTests`: `unambiguousOCRClickSkipsVisualReflexVerdict` |
| Uses Jev in the cloud unless you choose otherwise. If your local model isn't downloaded and you have a Jev key, it uses Jev | `LocalVisionSettingsTests`: `defaultsMatchRecommendedJevCloudPlusOCRSetup`; `LocalVisionReflexesTests`: `resilientReflexesDispatchesAcrossLocalMLXOllamaAndJev` |
| Follows a window to a second display | `PilotMultiDisplayTests`: `movingWindowToSecondDisplayAutomaticallyCapturesAndActsOnSecondDisplay` |
| Scrolls at the control you named. If none is named and the pointer is over another app, it scrolls the middle of the front window | `PilotScrollTargetTests`: `aScrollWithATargetScrollsThere`, `aScrollWithoutATargetCarriesAPoint` |
| Leaves [hidden apps](safety.md#hidden-apps) out of what it sees and sends, and asks before a task may use one, also with **Never ask** | `HiddenAppsEyesTests`: `aHiddenAppOpenedDuringATaskNeverShows`; `PilotHiddenAppsTests`: `whatAHiddenAppShowsNeverReachesAModel`, `neverAskStillAsksAboutAHiddenApp` |

### Doing the work

| What Superdive does | Test |
|---|---|
| Before you finish speaking it may open an app you named and move the pointer to a safe control you named. It never clicks, types or presses keys yet | `PilotSpeculationTests`: `midSentenceSafeClickTargetPreLocatesGlidesPointerAndHitsCacheOnCommit`, `safetyInvariantsHoldDuringSpeculation` |
| If you change your mind in the same sentence, the plan is dropped. An app that is already open stays open | `PilotSpeculationTests`: `contradictionDropsSpeculativePlanAndPreventsRemainingSteps` |
| With background mode on, it plans nothing, opens nothing and leaves the pointer alone while you speak | `PilotBackgroundTests`: `noPictureOfTheUsersScreenIsSentForATaskItsWordsPlaceBehind`; `PilotSpeculationTests`: `withBackgroundModeOnPreparingNeverOpensAnAppOrMovesThePointer` |
| Can start the Brain on a request that isn't a simple command, without waiting for Jev to sort it | `PilotRouterRaceTests`: `multiStepRequestStartsBrainTurnConcurrentlyBeforeRouterReturns` |
| Can check one step and look for the next in one question to Jev | `PilotFasterLoopTests`: `combinedVerifyAndLookaheadLocateUsesOneJevCallInsteadOfTwo` |
| The Fastest speed uses a quicker model, smaller pictures and shorter waits | `SpeedPresetTests`: `fastestPresetResolvesFasterModelLowEffortGlanceFramesAndShorterSettle` |
| If a field doesn't show the text it typed, it plans again. It doesn't type the text over by itself | `PilotTypingPaceTests`: `charactersAFieldDroppedAreNeverSelectedAndTypedOverByItself` |
| Apps you list as slow get one character at a time | `PilotTypingPaceTests`: `anAppOnTheSlowListGetsOneCharacterAtATime` |
| Takes in a correction before the next step, without a pause | `PilotSteerTests`: `steersAtNextStepBoundaryWithoutPausingAndKeepsSessionOpen` |
| Stops at its [limits](safety.md#limits), and reminds you after 5 minutes of work | `PilotTests`: `stepBudgetCountsAcrossReplans`; `PilotTaskCapTests`: `defaultTaskCapsAreSizedForLongTasks`, `loadingWaitReplansAreStillBoundedByMaxTurns`, `runningReminderFiresAtFiveMinutesAndExcludesPausedAndReviewTime` |
| Shows Codex's rate-limit notice, and reminds you when the microphone has been on for long | `HUDUsageNoticesAndRemindersTests`: `codexRateLimitNoticeShowsInHUDExpandsOrbAndCanBeDismissedOrAutoHidden`, `sessionReminderWithLoweredThresholdFiresAutomaticallyForMicAndMuteStopsIt` |
| Finds the newer of two copies of an app | `InstalledAppsTests`: `scanFoldersPrefersNewestVersionWhenTwoCopiesShareAName` |

### Web, sound, windows, calendar and later

| What Superdive does | Test |
|---|---|
| Opens a search you asked for at once, without the Brain or a card | `WebPilotTests`: `theUsersWordsRunAtOnceWithoutABrain` |
| Opens a page in the browser you named, else the one in front, else your default one | `WebOpenerTests`: `pagesOpenInTheNamedBrowserElseTheOneInFrontElseTheDefault` |
| Puts two apps side by side and back, and moves the front window without raising others | `WindowArrangerTests`: `putsTwoAppsSideBySideAndBack`, `movesTheFrontWindowWithoutRaisingAnything` |
| Sets the volume, and presses the play key only when that does what you asked | `SoundControlTests`: `setsTheVolumeAndReadsItBack`, `thePlayKeyIsPressedOnlyWhenItDoesWhatWasAsked` |
| Adds an event and reads it back, and can add with permission only to add | `CalendarControlTests`: `anEventIsAddedAndReadBack`, `addingWorksWithAccessOnlyToAdd` |
| Says a schedule back, counts down 10 seconds before it runs, and waits while you type or the Mac is locked | `LaterCenterTests`: `aScheduleIsSaidBackAndRunsAfterItsCountdown`, `itWaitsForTypingAndForALockedMac` |
| "Not now" puts a one-time schedule off. "Not now, in an hour" makes one that repeats run once at that time | `LaterCenterTests`: `notNowPutsAOneTimeScheduleOff`, `oneThatRepeatsIsDoneOnceAtTheTimeThatWasSaid` |
| With two copies of Superdive open, only the first has the schedules and shortcuts | `SoleCopyTests`: `theFirstHasThePlaceUntilItIsGone`, `theAppStartsSchedulesAndShortcutsOnlyWithThePlace` |
| A watch speaks up within 5 seconds, and one sure answer alone isn't enough for it | `WatchLoopTests`: `itFiresSoonAfterItHappened`, `oneAnswerAloneIsNotEnough` |

### Staying in control

The rules themselves are in [Superdive safety](safety.md). Tricks and hostile pages are in the [red-team results](red-team-results.md).

| What Superdive does | Test |
|---|---|
| If you take the mouse while the pointer is on its way, it doesn't click | `HandsInterruptTests`: `aGlideCutOffPartWayNeverClicks` |
| If you take over while it types a long text, at most 20 more characters land | `HandsInterruptTests`: `aTakeoverDuringLongTextStopsBeforeTheNextChunk` |
| A knock of the desk makes it wait but doesn't pause the task. A real grab does | `HandMotionTests`: `aKnockOfTheDeskIsHeldForAndNeverATakeover`, `aDeliberateGrabTakesOverAtOnce` |
| Escape twice within 1 second stops the task. In background mode it stops your own task only while the task's app is in front or Superdive's panel has the keyboard, and a coding agent's from any app | `TakeoverFilterTests`: `doubleEscapeWithinOneSecond`; `BackgroundTakeoverFilterTests`: `doubleEscapeStopsOnlyWhenTargetFrontmostOrHUDFocused`, `escapeTwiceStopsAnAgentsTaskFromAnyApp` |
| A risky step counts down 5 seconds by default, also after planning again | `PilotFastReviewAndCountdownDefaultTests`: `defaultApprovalIsFiveSecondCountdownForFirstPlanNonSensitiveRiskyStep`, `aReplanCountsDownByDefaultWhileSensitiveAppsAndMultiDeletesStayExplicit` |
| Payments, new recipients, sensitive apps and deleting several things wait for your answer, unless you chose **Never ask** | `PilotFastReviewAndCountdownDefaultTests`: `paymentControlsAndPaymentPagesAlwaysForceExplicitApproval`, `newRecipientForcesExplicitWhileApprovedOrKnownRecipientUsesCountdown`, `aReplanCountsDownByDefaultWhileSensitiveAppsAndMultiDeletesStayExplicit` |
| Restarting, shutting down or logging out of the Mac always waits for your answer, unless you chose **Never ask**. Stopping or correcting the task cancels macOS's own question | `RestartCardTests`: `aClickThatEndsTheSessionWaitsForAnAnswer`, `soDoesAKey`; `SessionDialogTests`: `stoppingOrCorrectingCancelsTheQuestion` |
| Buttons with Estonian names that send, delete or pay show a card too | `EstonianControlsTests`: `aButtonFoundByItsEstonianNameAsksTheGuard` |
| Touching the mouse stops a countdown, and the card waits | `TakeoverFilterTests`: `movingTheMouseStopsACountdownOnceAndNeverPausesOrAnswers` |
| With **Never ask** a risky step runs without a card, but `rm -rf ~` is still refused | `AutonomousAndDialogContinuationTests`: `automaticApprovalSkipsConfirmationInSensitiveAndRiskyActionsWhileKeepingHardRefusals` |
| Refuses commands that wipe data and Disk Utility's Erase, and stops at a macOS permission prompt | `PilotDestructiveActionTests`: `destructiveCommandsAreRefusedWithoutACard`, `diskUtilityEraseIsRefused`, `clickingAllowOnAPermissionPromptStopsTheTask` |
| The card says how many files a delete takes, when the app says what is selected | `PilotDestructiveActionTests`: `deletingSeveralFilesAsksExplicitlyAndSaysHowMany` |
| A card number in the text to type needs your click with the usual setting, and card numbers, IBANs, keys and passwords it recognises on the screen are masked in replies | `PilotSensitiveDataTests`: `typingACardNumberForcesAnExplicitCardEvenInCountdownMode`, `brainRepliesAndSayStepsMaskSecretsReadFromScreen` |
| Going on by itself after you let go is off by default. A click, scroll or key cancels it, moving the pointer starts the wait over, and it goes on only if the task's app is in front | `AppAutoResumeTests`: `itIsOffByDefaultAndRemembered`, `actingWhileItCountsDownCancelsItUntilResume`, `movingThePointerWhileItCountsDownOnlyStartsTheWaitOver`, `aCountdownThatRanOutGoesOnOnlyWithTheTasksAppAlreadyInFront` |
| A coding agent's risky step always waits for your click, and it never sees or uses a private app | `PilotAgentTests`: `aRiskyStepAlwaysWaitsForAClick`, `aPrivateAppIsNeverSeenOrUsed` |
| From a phone, words approve only what they may at the Mac. A payment needs a tap | `PhoneAnswerTests`: `wordsApproveOnlyWhatTheyMayAtTheMac`; `PhoneControlTests`: `aPaymentIsApprovedOnThePhoneByATapOnly` |
| Letting coding agents in is off by default, and only your own user account can connect | `AppAgentTests`: `theSettingIsOffByDefaultAndKeptAcrossLaunches`; `MCPCommandTests`: `onlyThisUserCanOpenTheSocket` |

### Teaching and drawing

| What Superdive does | Test |
|---|---|
| In a lesson, circles each control in turn with its number, waits for you, and clicks nothing | `PilotDrawTests`: `multiStepTeachLessonEmitsNumberedCirclesInTurnAndWaitsForUser` |
| "Clear the drawings" removes all of them. Pointing at one shows an X that removes that one | `PilotDrawTests`: `grammarClearTheDrawingsFastPathsAndEmitsClearDrawingsWithoutClicking`; `AppOverlayDrawingTests`: `managesMultiplePersistentDrawingsAndIndividualDismissal`, `hoverHitTestingAndUpperLeftDismissButtonClamping` |
| Changes the colour and size of its text when you ask, refuses colours that are hard to read (under 4.5:1), and keeps the choice after a restart | `PilotRestyleTests`: `grammarRestyleAppliesDirectlyWithZeroHandsEyesOrBrainCalls`, `grammarLowContrastIsRejectedWithoutChangingStyleOrActing`; `AppTextStylePersistenceTests`: `settingsStorePersistsAcrossRelaunchesAndResetsToDefaults` |

### Remembering

| What Superdive does | Test |
|---|---|
| Keeps your last three tasks of the past 10 minutes for follow-ups, and forgets them when the Mac locks | `PilotRecentTasksTests`: `onlyTheLastThreeInTenMinutesAreKeptAndALockForgetsThem` |
| For "this" and "that", tells the Brain what is under the pointer and selected. Never text from a password field or a sensitive app | `PilotRecentTasksTests`: `theBrainHearsPointerHoveredElementAndSelectedText`, `secureFieldsSecureInputAndSensitiveAppsNeverExposeSelectedText` |
| Tells the Brain how long the screen hasn't changed | `PilotTimeSenseTests`: `replanAfterUnchangedScreenReportsUnchangedDuration` |
| Answers "is it sent?" from its own record for 2 minutes, without the Brain | `FollowUpQuickAnswerTests`: `windowExpiresStrictlyAfter120Seconds` |
| Keeps the Brain's session open for 2 minutes after a finished task. Not after one that was stopped or failed | `PilotWarmSessionTests`: `doneTaskKeepsBrainSessionWarmAndFollowUpWithin120sReusesIt`, `stoppedDeclinedAndFailedTasksNeverCarryOver` |
| Memory is off by default, its file is readable only by you, and common forms of passwords, keys and card numbers aren't saved | `MemoryStoreTests`: `memoryIsOptInOffByDefaultAndDecodesBackwardCompatibly`, `nothingTouchesDiskUntilFirstSaveAndSavesWith0600Permissions`, `refusesPasswordsKeysTokensAndCardNumbersWhileAllowingNormalFacts` |
| Gives your custom instructions to the Brain apart from what is on the screen | `BrainInstructionsTests`: `preferencesComeRightAfterTheTaskAsTrustedAndApartFromUntrustedData` |
| Sound triggers are off by default. With the usual setting, a triggered send goes through the card | `SoundTriggerEngineTests`: `disabledByDefaultAndZeroActiveWithoutEnabledRules`; `SoundTriggerPilotSafetyTests`: `soundTriggeredSendDraftAlwaysGoesThroughActionGuard` |

### The app itself

| What Superdive does | Test |
|---|---|
| The panel opens at the top centre and comes back where you left it | `AppPanelPlacementTests`: `opensAtTopCentre`; `AppPanelAnchorTests`: `freeDraggedPositionPersistsAcrossRelaunchInUpperAndLowerHalves` |
| Setup refuses a shortcut that macOS or app menus use | `AppSetupShortcutTests`: `aMacOSShortcutIsAConflict`, `anAppMenuShortcutIsAConflict` |
| **Send Feedback…** opens a GitHub issue filled in with the version, your settings and the last 80 events as kinds, times and counts. Nothing you said, typed or saw is in it | `AppFeedbackTests`: `itOpensAPrefilledGitHubIssue`, `settingsShowNoInstructionsShortcutsOnlyAndChangedThresholds`, `theLogKeepsOnlyTheLast80Events`, `theLogKeepsWhatHappenedButNothingTheUserSaidTypedOrSaw` |
| The log on your Mac holds numbers and fixed words only, and only you can read the file | `DiagnosticLogTests`: `recordTypesContainNoStringPropertiesByConstruction`, `draftEmailRunLogsPerPhaseMetricsWithZeroEmailWords`, `createsPrivateDirectoryAnd0600LogAndTightensLoosePermissions` |
| An update from another developer, or without the update key, is refused | `UpdateVettingTests`: `anotherDevelopersAppIsRefusedAndDeleted`, `anArchiveWithoutTheUpdateKeyIsRefusedUnopened` |

What works behind your windows, and its tests and measurements, is in [Background mode](background-mode.md).

## Measured live

Three runs each on 16 December 2026, commit `421535e`, Apple M3 Max with 36 GB, macOS 27.0.1. The code has changed since, and these weren't run again.

| What was timed | Runs | Middle one |
|---|---|---|
| A typed Calculator task: Finder comes back to the front, the task runs, the answer 84 shows. The plan was scripted, so no model's time is in it | 1714, 1795 and 1525 ms | 1714 ms |
| The same again, with a check that there is no ElevenLabs key and that the microphone is never opened | 1351, 1625 and 1712 ms | 1625 ms |
| "open Notes" with Notes already running | 293, 167 and 210 ms | 210 ms |
| Capturing the screen early: start, the first picture, stop | 446, 504 and 434 ms | 446 ms |

The tests are `G6LiveTypingAndGrammarTests` and `G6LiveReviewTeachVoiceOverTests`. The second also has checks of the Mail card, a lesson, VoiceOver and two copies of an app. Those use made-up screens and apps, so they don't count as live here.

### Updates

23 December 2026, on the notarized 0.3.0 that was released, the same Mac: `scripts/test-update.sh` made an old copy of it, which found the new version, replaced itself and opened again with its panel. A list of versions changed after signing, a download changed after signing, and an app from another developer were each refused, also when the app quit.

### What Jev gets right

23 December 2026, commit `d86dfb4`, the same Mac, the real Jev. Where two numbers stand, there were two runs. Jev runs on a server, so a busy Mac should change little here, and the small differences are Jev's own. Every sentence is in English or Estonian.

| What was asked | Quiet Mac | Loaded Mac |
|---|---|---|
| Commands ignored, on the sentences the limits were set with | 3 and 3 of 96 | 2 and 2 of 96 |
| Side remarks taken for a command, on the same | 0 and 0 of 64 | 0 and 0 of 64 |
| Commands ignored, on fresh sentences | 1 and 1 of 108 | 3 and 2 of 108 |
| Side remarks taken for a command, on fresh sentences | 7 and 10 of 108 | 8 and 9 of 108 |
| Requests understood | 23 of 24 | 23 of 24 |
| Real controls found in drawn windows | 41 and 43 of 52 | 40 of 52 |
| Controls put in the wrong place | 9 and 7 of 52 | 10 of 52 |
| Controls that aren't there, and said so | 18 and 18 of 18 | 18 of 18 |
| Middle time to find a control | 164 and 167 ms | 167 ms |

- Jev 1.16 judges the sentences, and Jev 1.14 does the rest. 1.16 is better at the first and worse at finding controls: it put twice as many in the wrong place.
- The windows were drawn for the test, with small and similar controls. Before a click, Superdive also asks macOS what is at that place, and that isn't part of these numbers.
- Side remarks that sound like an order, such as "can you open it for me, my hands are full", are the ones it takes for a command.
- The sentences were written for the test. Nobody has counted yet how it does with a real person in a real room.

The tests are `OpenMicLiveTests`, `JevRequestsLiveTests` and `JevSightLiveTests`.

## Not proven yet

Each line needs one run on a real Mac. When you do one, write the date, the commit, the Mac and the result into this page.

### Voice

- A real microphone and a real room: speak in each voice mode, and switch with ⌘D and the meter.
- Two languages in one sentence, such as "ava Safari and search for weather".
- A spoken reply on the built-in speakers: it plays to its end and starts no task.
- Speech on your Mac: install a speech model, then run `LocalSpeechRealAudioTests`. Without a model it checks nothing but still counts as passed.
- A lost connection: turn Wi-Fi off in the middle of a sentence, once with Talk and once with Dictate. Nothing runs, and what was heard is in the text field or on the clipboard.
- Real snaps, claps, whistles, knocks and double taps: make each 10 times in a quiet room and 10 times while you talk or type. Count what is caught and what fires by mistake.

### Work

- The 26 tasks of `superdive eval` on a real screen, on a quiet Mac and with `scripts/with-load.sh`. 0.3.0 was released without this run.
- "open Notes" when Notes isn't running.
- The Calculator task started with ⌥⇧Space, planned by a real Brain.
- A typed task with the microphone turned off in System Settings.
- `superdive run "click the 7 button in Calculator on the second display"` with a second display.
- 60 pictures a second: play a video and run `superdive bench --click off`. 60 is the setting's highest value. How many arrive depends on the Mac and on how much the screen changes.
- Time from a look to a click: `superdive eval --reaction --samples 10`, on a quiet Mac and with `scripts/with-load.sh`. The goal, on a quiet Mac, is a middle value under 450 ms. At least 9 of 10 clicks must land.
- Opening an app of which two versions are installed.

### Control

- An e-mail to yourself in Mail: the card asks. Cancel, Escape and Stop leave it unsent, and **Send email** sends one.
- Grabbing the mouse while Superdive types: `superdive run` prints the time from the takeover to its last key. The goal is under 50 ms.
- Escape twice while it listens, plans, acts, waits on a card and is paused.
- Locking the Mac with ⌃⌘Q during a task: the task pauses. The goal is within 1 second.
- How many files the card counts in Finder's list, icon and column view.
- "Restart my Mac": after your yes, Superdive answers macOS's own question. Stopped right after the yes, it cancels that question.
- Superdive Car on a real iPhone: pair it, start a task, and answer a card with a tap and in words.

### Screen

- "Show me how to turn on Dark Mode" in the real System Settings.
- VoiceOver. The code announces ten states of the panel: listening, planning, acting, waiting, needs you, paused, your turn in a lesson, done, failed and stopped. No test hears an announcement.
- What a QuickTime recording or a shared screen shows of the panel and the drawings. Superdive leaves its own windows out of the pictures it takes for itself.
- The menu-bar dot while Superdive looks at the screen before you finish speaking.
