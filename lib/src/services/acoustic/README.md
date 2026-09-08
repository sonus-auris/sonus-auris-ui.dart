# lib/src/services/acoustic

The on-device acoustic analysis and search-index engine. Everything here runs
locally on the phone inside the configured plaintext retention window. Raw audio
is encrypted before cloud transfer, and derived search artifacts require a
separate explicit upload consent.

Realtime detection pipeline: decimated mono audio → per-frame FFT features →
each detector → `AcousticDetection` events. `AcousticAnalyzer` (one level up)
drives this on a background isolate so capture never blocks.

Search-index pipeline: normalized mono audio → Hann-windowed real FFT → robust
local spectral peaks → bounded anchor/target peak pairs → compact SHA-256-derived
64-bit landmark hashes plus time offsets. Full FFT or spectrogram matrices are
never uploaded as ordinary index rows. In parallel, each independently detected
event may produce a timestamped description, optional transcript excerpt, tags,
entities, language, confidence, and model provenance for PostgreSQL full-text
and compatible audio/text embedding search.

Text is not converted into a Fourier transform. Audio excerpts use acoustic
landmarks; human-language queries use descriptions, full-text search, and a
joint semantic space. Candidate lists meet only in the versioned explainable
ranking layer.

- **[spectral_features.dart](spectral_features.dart)** — `SpectralAnalyzer` /
  `SpectralFrame`: the shared FFT front-end producing per-frame features
  (centroid, flatness, spectral and time-domain crest, band ratios, RMS/dB,
  peak amplitude, and clipping rate) every detector consumes.
- **[audio_search_indexer.dart](audio_search_indexer.dart)** — bounded
  Shazam-style Fourier landmark extraction, independent overlapping description
  documents, deterministic local search terms, and immutable
  index-generation/source-revision coordinates. Its historical
  `toCloudDerivedPayload` projection is incomplete internal compatibility data,
  not the public protocol message.
- **[audio_search_artifact_batch.dart](audio_search_artifact_batch.dart)** — the
  canonical cloud boundary. It builds a complete owner-free
  `AudioSearchArtifactBatch`, adds deterministic landmark UUIDs and the exact
  fingerprint parameter digest, strips SQL-only `search_terms`, enforces UUID,
  duration, chronology, consent, and upload-mode constraints, and derives a
  semantic idempotency key that excludes retry operation identity.
- **[acoustic_pipeline.dart](acoustic_pipeline.dart)** — fans frames out to the
  enabled detectors (`AcousticDetectorFlags`) and collects their detections.
- **[snore_detector.dart](snore_detector.dart)** — low, tonal, rhythmic bursts →
  snore episodes; watches for apnea-like gaps.
- **[music_detector.dart](music_detector.dart)** — loud, pitched, beat-carrying
  audio → music.
- **[speech_detector.dart](speech_detector.dart)** — loud, voiced-band,
  syllable-modulated audio → speech.
- **[safety_sound_detector.dart](safety_sound_detector.dart)** — sudden level
  rise plus transient/broadband evidence → sudden loud noise; sustained loud
  speech-band energy → raised voice; three separated raised-voice bursts → a
  possible argument *pattern*. These labels never assert an accident, speaker
  count, identity, or that an argument actually occurred.
- **[sleep_cycle_detector.dart](sleep_cycle_detector.dart)** — heuristic,
  non-diagnostic estimate of personal sleep-cycle length (with optional cycle
  alarms) from FFT/snore/quiet/arousal cues.

Finalized WAV segments are also analyzed off the realtime path by
`../spectral_sidecar.dart`. Its versioned feature track and compact detection
summary are written before upload draining begins. Direct S3 uploads put the
sidecar next to the audio and encrypt it independently; backend uploads attach
the compact summary to the segment metadata.

## Privacy and lifecycle rules

- `localOnly` produces no cloud payload.
- `derivedSearch` uploads complete protocol batches containing descriptions,
  compact landmarks, and compatible embeddings only after a separate
  derived-search consent receipt.
- `rawAndDerived` additionally requires at least one already-encrypted,
  provider-neutral object reference and the independent raw-audio transfer
  policy. This module never contains credentials or raw bytes.
- Multiple simultaneous sounds retain distinct event IDs and may share an
  `overlapGroupId` without being collapsed.
- Every cloud artifact is bound to an immutable index generation and positive,
  recording-local source revision so retries, reindexing, and tombstones remain
  deterministic.
- Batch and event IDs admitted to the public protocol are canonical UUIDs.
  Local provisional IDs must be resolved before cloud admission.
- `createdAt` is immutable artifact creation time and must be preserved across
  retries. Transport attempt time belongs in the sync envelope.
