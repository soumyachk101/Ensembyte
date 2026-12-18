# Composer/
> L2 | Parent: ../../AGENTS.md

- AttachmentFlight.swift passes a picked file's screen position to the attachment chip.
- ComposerDictation.swift streams dictation into the active draft and exposes the microphone button.
- ComposerTextView.swift connects AppKit text editing, selection and shortcuts to the SwiftUI draft.
- ComposerView.swift assembles the editor, draft actions, model chip and request popovers. It shows when an edited handoff requires Send. The usage popover follows the thread account.
- ComposerWorkingDots.swift uses Core Animation replicators for progress and completion sweeps.
- DownloadsPopover.swift previews recent downloads and forwards a picked attachment.
- EditorAttachments.swift shows attachments in the prompt editor.
- EffortSlider.swift shares EffortSliderCard between the composer and pinned model settings. It previews a drag locally and commits one EffortScale choice on release.
- EffortTrack.swift draws the provider or Hydra pair palette and a time-based waveform. Only the visible track requests frames.
- FollowUpEditor.swift edits the queued prompt held by ThreadRuntime.
- FollowUpQueueTab.swift presents queued follow-ups and their steering actions.
- HydraFusedPairIcon.swift displays the Hydra mark on a paired model chip.
- ModelEffortButton.swift opens the shared slider or ModelList. AppModel receives model, speed and effort changes.
- PromptEditor.swift combines text, files and submit controls for existing prompts.
- QuestionTab.swift opens the current provider question and submits answers.
- RequestCards.swift renders pending tool approval choices.
- ThreadChangesTab.swift opens the current turn's changes from the composer.

[PROTOCOL]: Update this header on change, then check AGENTS.md
