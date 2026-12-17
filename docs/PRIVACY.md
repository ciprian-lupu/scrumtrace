# What leaves your Mac

Screen recordings, system audio, microphone audio and raw events are saved in the private `archive/` directory. WhisperKit and speaker identification run locally. First use may download models. The transcript glossary is stored with its project context and applied locally during manual review.

## Cloud speech

A cloud transcription profile requires separate permission to upload audio **before** transcription. The prompt identifies the service, model, source and recording duration when known. A later choice to export locally applies to AI analysis. It cannot undo a cloud speech request.

## AI analysis

Local transcription and slicing start without waiting for an AI decision. If Claude Code or Codex / ChatGPT is selected, the review shows each pending destination and the content ScrumTrace will supply through that service's CLI.

- The system instructions and user prompt include the relevant transcript excerpt, Shot notes and product context.
- Window titles and scrubbed URLs may appear in the text.
- Each request can include up to four JPEG stills. The AI analysis request excludes audio and video.

**Local export only** declines the upload and remains in effect for the same destinations. **Approve upload** records the decision and content fingerprints in the private manifest. Retry can reuse that approval for unchanged inputs and destinations. Manual promotion of a new primary transcript revokes prior approval. Changes between preview and dispatch block the affected request.

## Sharing files

Review `export/` before sharing it. It can contain media clips, screenshots and, if enabled, the full transcript. Opening the private archive in Codex is a separate action with its own confirmation. It copies the full recording into the recording's shared Codex project.

## Retention

Sessions stay under `~/Movies/ScrumTrace/sessions` until you delete them or set a retention window in Settings → General.

## Other participants

You are the controller. Tell people before Record. Use [PARTICIPANT_NOTICE.md](PARTICIPANT_NOTICE.md).
