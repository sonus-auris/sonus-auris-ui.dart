import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fftea/fftea.dart';

/// Cloud-upload policy for search artifacts.
///
/// Local analysis is always allowed after the user enables on-device analysis.
/// A non-local mode additionally requires a separate derived-search consent
/// receipt. Raw audio upload is controlled independently by the caller.
enum AudioSearchUploadMode { localOnly, derivedSearch, rawAndDerived }

/// Immutable parameters for one Fourier landmark compatibility space.
class FourierLandmarkConfig {
  const FourierLandmarkConfig({
    this.extractorRevision = 'sonus-landmark-v1',
    this.sampleRateHz = 16000,
    this.fftSize = 2048,
    this.hopSize = 512,
    this.minFrequencyHz = 80,
    this.maxFrequencyHz = 7800,
    this.peaksPerFrame = 6,
    this.peakNeighborhoodBins = 3,
    this.minimumPeakPowerRatio = 0.02,
    this.fanout = 8,
    this.minimumTargetDeltaFrames = 1,
    this.maximumTargetDeltaFrames = 20,
    this.maximumSamples = 16000 * 60 * 5,
    this.maximumFrames = 10000,
    this.maximumLandmarks = 200000,
  });

  final String extractorRevision;
  final int sampleRateHz;
  final int fftSize;
  final int hopSize;
  final int minFrequencyHz;
  final int maxFrequencyHz;
  final int peaksPerFrame;
  final int peakNeighborhoodBins;
  final double minimumPeakPowerRatio;
  final int fanout;
  final int minimumTargetDeltaFrames;
  final int maximumTargetDeltaFrames;
  final int maximumSamples;
  final int maximumFrames;
  final int maximumLandmarks;

  void validate() {
    if (extractorRevision.trim().isEmpty ||
        utf8.encode(extractorRevision).length > 160 ||
        !RegExp(r'^[A-Za-z0-9._:/+-]+$').hasMatch(extractorRevision)) {
      throw ArgumentError.value(
        extractorRevision,
        'extractorRevision',
        'must be a bounded compatibility identifier',
      );
    }
    if (sampleRateHz < 8000 || sampleRateHz > 192000) {
      throw ArgumentError.value(sampleRateHz, 'sampleRateHz');
    }
    if (fftSize < 64 ||
        fftSize > 262144 ||
        (fftSize & (fftSize - 1)) != 0) {
      throw ArgumentError.value(fftSize, 'fftSize', 'must be a power of two');
    }
    if (hopSize < 1 || hopSize > fftSize) {
      throw ArgumentError.value(hopSize, 'hopSize');
    }
    if (minFrequencyHz < 0 ||
        maxFrequencyHz <= minFrequencyHz ||
        maxFrequencyHz > sampleRateHz ~/ 2) {
      throw ArgumentError('frequency bounds must be ordered below Nyquist');
    }
    if (peaksPerFrame < 1 || peaksPerFrame > 64) {
      throw ArgumentError.value(peaksPerFrame, 'peaksPerFrame');
    }
    if (peakNeighborhoodBins < 1 || peakNeighborhoodBins > 64) {
      throw ArgumentError.value(
        peakNeighborhoodBins,
        'peakNeighborhoodBins',
      );
    }
    if (!minimumPeakPowerRatio.isFinite ||
        minimumPeakPowerRatio <= 0 ||
        minimumPeakPowerRatio > 1) {
      throw ArgumentError.value(
        minimumPeakPowerRatio,
        'minimumPeakPowerRatio',
      );
    }
    if (fanout < 1 || fanout > 128) {
      throw ArgumentError.value(fanout, 'fanout');
    }
    if (minimumTargetDeltaFrames < 1 ||
        maximumTargetDeltaFrames < minimumTargetDeltaFrames ||
        maximumTargetDeltaFrames > 4096) {
      throw ArgumentError('invalid target frame range');
    }
    if (maximumSamples < fftSize ||
        maximumFrames < 1 ||
        maximumLandmarks < 1) {
      throw ArgumentError('resource limits must be positive');
    }
  }

  String get parameterDigest {
    final canonical = [
      extractorRevision,
      sampleRateHz,
      fftSize,
      hopSize,
      minFrequencyHz,
      maxFrequencyHz,
      peaksPerFrame,
      peakNeighborhoodBins,
      minimumPeakPowerRatio.toStringAsPrecision(17),
      fanout,
      minimumTargetDeltaFrames,
      maximumTargetDeltaFrames,
    ].join('|');
    return sha256.convert(utf8.encode(canonical)).toString();
  }
}

/// A compact Shazam-style spectral peak-pair posting.
class AudioSearchLandmark {
  const AudioSearchLandmark({
    required this.extractorRevision,
    required this.parameterDigest,
    required this.hashHex,
    required this.anchorOffsetMs,
    required this.anchorFrequencyBin,
    required this.targetFrequencyBin,
    required this.deltaTimeMs,
  });

  final String extractorRevision;
  final String parameterDigest;
  final String hashHex;
  final int anchorOffsetMs;
  final int anchorFrequencyBin;
  final int targetFrequencyBin;
  final int deltaTimeMs;

  Map<String, Object> toJson() => <String, Object>{
    'fingerprint_version': extractorRevision,
    'parameters_sha256': parameterDigest,
    'fingerprint_hash': hashHex,
    'anchor_offset_ms': anchorOffsetMs,
    'anchor_frequency_bin': anchorFrequencyBin,
    'target_frequency_bin': targetFrequencyBin,
    'delta_time_ms': deltaTimeMs,
  };
}

/// One independently searchable auditory event layer.
///
/// Multiple instances may overlap the same recording interval. For example, a
/// spoken sentence, road noise, and a metallic rattle remain separate layers.
class AudioDescriptionIndexDocument {
  AudioDescriptionIndexDocument({
    required this.eventId,
    required this.recordingId,
    required this.startOffsetMs,
    required this.endOffsetMs,
    required this.eventKind,
    required this.languageTag,
    required this.descriptorModel,
    required this.descriptorModelVersion,
    required this.confidence,
    required this.indexGeneration,
    required this.sourceRevision,
    required this.retentionExpiresAt,
    this.description,
    this.transcriptExcerpt,
    this.tags = const <String>[],
    this.entities = const <String>[],
    this.overlapGroupId,
  }) {
    _validate();
  }

  final String eventId;
  final String recordingId;
  final String? overlapGroupId;
  final int startOffsetMs;
  final int endOffsetMs;
  final String eventKind;
  final String languageTag;
  final String descriptorModel;
  final String descriptorModelVersion;
  final double confidence;
  final String indexGeneration;
  final int sourceRevision;
  final DateTime retentionExpiresAt;
  final String? description;
  final String? transcriptExcerpt;
  final List<String> tags;
  final List<String> entities;

  static const Set<String> supportedEventKinds = <String>{
    'speech',
    'music',
    'alarm',
    'impact',
    'animal',
    'machinery',
    'traffic',
    'ambience',
    'other',
  };

  String get searchTerms {
    final seen = <String>{};
    final output = <String>[];
    void add(String? value) {
      if (value == null) return;
      final normalized = _normalizeText(value);
      if (normalized.isNotEmpty && seen.add(normalized)) output.add(normalized);
    }

    add(description);
    add(transcriptExcerpt);
    for (final tag in tags) add(tag);
    for (final entity in entities) add(entity);
    add(eventKind);
    return output.join(' ');
  }

  Map<String, Object?> toJson({
    required String privacyScope,
    required String provenance,
    String? consentReceiptId,
  }) => <String, Object?>{
    'event_id': eventId,
    'recording_id': recordingId,
    if (overlapGroupId != null) 'overlap_group_id': overlapGroupId,
    'source_interval': <String, int>{
      'start_ms': startOffsetMs,
      'end_ms': endOffsetMs,
    },
    'event_kind': eventKind,
    if (description != null) 'description': description,
    if (transcriptExcerpt != null) 'transcript_excerpt': transcriptExcerpt,
    'search_terms': searchTerms,
    'tags': List<String>.unmodifiable(tags),
    'entities': List<String>.unmodifiable(entities),
    'language': languageTag,
    'confidence': confidence,
    'descriptor_model': descriptorModel,
    'descriptor_model_version': descriptorModelVersion,
    'provenance': provenance,
    'privacy_scope': privacyScope,
    if (consentReceiptId != null) 'consent_receipt_id': consentReceiptId,
    'index_generation': indexGeneration,
    'source_revision': sourceRevision,
    'retention_expires_at': retentionExpiresAt.toUtc().toIso8601String(),
  };

  void _validate() {
    _requireBounded(eventId, 'eventId', 160);
    _requireBounded(recordingId, 'recordingId', 160);
    if (overlapGroupId != null) {
      _requireBounded(overlapGroupId!, 'overlapGroupId', 160);
    }
    if (startOffsetMs < 0 || endOffsetMs <= startOffsetMs) {
      throw ArgumentError('event offsets must form a positive interval');
    }
    if (!supportedEventKinds.contains(eventKind)) {
      throw ArgumentError.value(eventKind, 'eventKind');
    }
    if (!RegExp(r'^[A-Za-z0-9-]{1,35}$').hasMatch(languageTag)) {
      throw ArgumentError.value(languageTag, 'languageTag');
    }
    _requireBounded(descriptorModel, 'descriptorModel', 160);
    _requireBounded(
      descriptorModelVersion,
      'descriptorModelVersion',
      160,
    );
    if (!confidence.isFinite || confidence < 0 || confidence > 1) {
      throw ArgumentError.value(confidence, 'confidence');
    }
    if (!RegExp(r'^[A-Za-z0-9._~:+/-]{1,160}$')
        .hasMatch(indexGeneration)) {
      throw ArgumentError.value(indexGeneration, 'indexGeneration');
    }
    if (sourceRevision < 1) {
      throw ArgumentError.value(sourceRevision, 'sourceRevision');
    }
    if (!retentionExpiresAt.isUtc) {
      throw ArgumentError('retentionExpiresAt must be UTC');
    }
    _requireOptionalBounded(description, 'description', 16384);
    _requireOptionalBounded(
      transcriptExcerpt,
      'transcriptExcerpt',
      32768,
    );
    _requireUniqueBounded(tags, 'tags', 64, 160);
    _requireUniqueBounded(entities, 'entities', 64, 240);
    if ((description == null || description!.trim().isEmpty) &&
        (transcriptExcerpt == null || transcriptExcerpt!.trim().isEmpty) &&
        tags.isEmpty &&
        entities.isEmpty) {
      throw ArgumentError('an event needs searchable description content');
    }
    if (utf8.encode(searchTerms).length > 65536) {
      throw ArgumentError('normalized search terms exceed 65536 UTF-8 bytes');
    }
  }
}

/// Local search artifacts for one recording revision.
class OnDeviceAudioSearchIndex {
  OnDeviceAudioSearchIndex({
    required this.recordingId,
    required this.indexGeneration,
    required this.sourceRevision,
    required List<AudioDescriptionIndexDocument> descriptions,
    required List<AudioSearchLandmark> landmarks,
  }) : descriptions = List<AudioDescriptionIndexDocument>.unmodifiable(
         descriptions,
       ),
       landmarks = List<AudioSearchLandmark>.unmodifiable(landmarks) {
    _requireBounded(recordingId, 'recordingId', 160);
    if (!RegExp(r'^[A-Za-z0-9._~:+/-]{1,160}$')
        .hasMatch(indexGeneration)) {
      throw ArgumentError.value(indexGeneration, 'indexGeneration');
    }
    if (sourceRevision < 1) {
      throw ArgumentError.value(sourceRevision, 'sourceRevision');
    }
    if (descriptions.length > 4096 || landmarks.length > 200000) {
      throw ArgumentError('audio-search artifact collection limit exceeded');
    }
    if (descriptions.any(
      (document) =>
          document.recordingId != recordingId ||
          document.indexGeneration != indexGeneration ||
          document.sourceRevision != sourceRevision,
    )) {
      throw ArgumentError('description coordinate does not match the index');
    }
  }

  final String recordingId;
  final String indexGeneration;
  final int sourceRevision;
  final List<AudioDescriptionIndexDocument> descriptions;
  final List<AudioSearchLandmark> landmarks;

  /// Produces derived cloud artifacts only when the separate search consent is
  /// present. Local-only mode deliberately returns `null` so callers cannot
  /// accidentally enqueue local descriptions or fingerprints for upload.
  Map<String, Object?>? toCloudDerivedPayload({
    required AudioSearchUploadMode uploadMode,
    String? consentReceiptId,
  }) {
    if (uploadMode == AudioSearchUploadMode.localOnly) return null;
    _requireBounded(consentReceiptId ?? '', 'consentReceiptId', 160);
    final privacyScope = 'cloud_search';
    return <String, Object?>{
      'recording_id': recordingId,
      'index_generation': indexGeneration,
      'source_revision': sourceRevision,
      'upload_mode': switch (uploadMode) {
        AudioSearchUploadMode.localOnly => 'local_only',
        AudioSearchUploadMode.derivedSearch => 'derived_search',
        AudioSearchUploadMode.rawAndDerived => 'raw_and_derived',
      },
      'consent_receipt_id': consentReceiptId,
      'event_layers': descriptions
          .map(
            (document) => document.toJson(
              privacyScope: privacyScope,
              provenance: 'on_device',
              consentReceiptId: consentReceiptId,
            ),
          )
          .toList(growable: false),
      'landmarks': landmarks
          .map((landmark) => landmark.toJson())
          .toList(growable: false),
    };
  }
}

/// Extracts compact landmark hashes from a mono normalized waveform.
///
/// The extractor stores peak-pair hashes and time offsets, not FFT matrices.
/// One instance caches the FFT plan and Hann window and can be reused.
class FourierLandmarkExtractor {
  FourierLandmarkExtractor(this.config)
    : _fft = FFT(config.fftSize),
      _window = _hann(config.fftSize) {
    config.validate();
  }

  final FourierLandmarkConfig config;
  final FFT _fft;
  final Float64List _window;

  List<AudioSearchLandmark> extract(Float64List samples) {
    if (samples.length > config.maximumSamples) {
      throw ArgumentError('waveform exceeds maximumSamples');
    }
    for (var index = 0; index < samples.length; index++) {
      final sample = samples[index];
      if (!sample.isFinite || sample.abs() > 1.000001) {
        throw ArgumentError.value(
          sample,
          'samples[$index]',
          'must be finite and normalized to -1..1',
        );
      }
    }
    if (samples.length < config.fftSize) return const <AudioSearchLandmark>[];

    final frameCount =
        ((samples.length - config.fftSize) ~/ config.hopSize) + 1;
    if (frameCount > config.maximumFrames) {
      throw ArgumentError('waveform exceeds maximumFrames');
    }

    final peaksByFrame = List<List<_SpectralPeak>>.generate(
      frameCount,
      (frameIndex) => _extractFramePeaks(samples, frameIndex),
      growable: false,
    );
    final parameterDigest = config.parameterDigest;
    final landmarks = <AudioSearchLandmark>[];
    final dedupe = <String>{};

    for (var anchorFrame = 0; anchorFrame < peaksByFrame.length; anchorFrame++) {
      final anchors = peaksByFrame[anchorFrame];
      if (anchors.isEmpty) continue;
      for (final anchor in anchors) {
        final targets = <_PeakTarget>[];
        final lastFrame = math.min(
          peaksByFrame.length - 1,
          anchorFrame + config.maximumTargetDeltaFrames,
        );
        for (
          var targetFrame = anchorFrame + config.minimumTargetDeltaFrames;
          targetFrame <= lastFrame;
          targetFrame++
        ) {
          final deltaFrames = targetFrame - anchorFrame;
          for (final peak in peaksByFrame[targetFrame]) {
            targets.add(
              _PeakTarget(
                peak: peak,
                deltaFrames: deltaFrames,
              ),
            );
          }
        }
        targets.sort((left, right) {
          final byDelta = left.deltaFrames.compareTo(right.deltaFrames);
          if (byDelta != 0) return byDelta;
          final byPower = right.peak.power.compareTo(left.peak.power);
          if (byPower != 0) return byPower;
          return left.peak.bin.compareTo(right.peak.bin);
        });

        for (final target in targets.take(config.fanout)) {
          final deltaTimeMs = _samplesToMilliseconds(
            target.deltaFrames * config.hopSize,
          );
          final anchorOffsetMs = _samplesToMilliseconds(
            anchorFrame * config.hopSize,
          );
          final hashHex = _hashLandmark(
            anchor.bin,
            target.peak.bin,
            target.deltaFrames,
          );
          final key = '$hashHex|$anchorOffsetMs|${anchor.bin}|'
              '${target.peak.bin}|$deltaTimeMs';
          if (!dedupe.add(key)) continue;
          landmarks.add(
            AudioSearchLandmark(
              extractorRevision: config.extractorRevision,
              parameterDigest: parameterDigest,
              hashHex: hashHex,
              anchorOffsetMs: anchorOffsetMs,
              anchorFrequencyBin: anchor.bin,
              targetFrequencyBin: target.peak.bin,
              deltaTimeMs: deltaTimeMs,
            ),
          );
          if (landmarks.length > config.maximumLandmarks) {
            throw StateError('maximumLandmarks exceeded');
          }
        }
      }
    }

    landmarks.sort((left, right) {
      final byOffset = left.anchorOffsetMs.compareTo(right.anchorOffsetMs);
      if (byOffset != 0) return byOffset;
      final byHash = left.hashHex.compareTo(right.hashHex);
      if (byHash != 0) return byHash;
      final byAnchor = left.anchorFrequencyBin.compareTo(
        right.anchorFrequencyBin,
      );
      if (byAnchor != 0) return byAnchor;
      return left.targetFrequencyBin.compareTo(right.targetFrequencyBin);
    });
    return List<AudioSearchLandmark>.unmodifiable(landmarks);
  }

  List<_SpectralPeak> _extractFramePeaks(
    Float64List samples,
    int frameIndex,
  ) {
    final start = frameIndex * config.hopSize;
    var mean = 0.0;
    for (var index = 0; index < config.fftSize; index++) {
      mean += samples[start + index];
    }
    mean /= config.fftSize;

    final windowed = Float64List(config.fftSize);
    for (var index = 0; index < config.fftSize; index++) {
      windowed[index] = (samples[start + index] - mean) * _window[index];
    }
    final spectrum = _fft.realFft(windowed).discardConjugates();
    final power = spectrum.squareMagnitudes();
    final minBin = math.max(
      1,
      (config.minFrequencyHz * config.fftSize / config.sampleRateHz).ceil(),
    );
    final maxBin = math.min(
      power.length - 2,
      (config.maxFrequencyHz * config.fftSize / config.sampleRateHz).floor(),
    );
    if (maxBin < minBin) return const <_SpectralPeak>[];

    var maximumPower = 0.0;
    for (var bin = minBin; bin <= maxBin; bin++) {
      maximumPower = math.max(maximumPower, power[bin]);
    }
    if (maximumPower <= 1e-18) return const <_SpectralPeak>[];
    final threshold = maximumPower * config.minimumPeakPowerRatio;
    final candidates = <_SpectralPeak>[];
    for (var bin = minBin; bin <= maxBin; bin++) {
      final candidatePower = power[bin];
      if (candidatePower < threshold) continue;
      final neighborhoodStart = math.max(
        minBin,
        bin - config.peakNeighborhoodBins,
      );
      final neighborhoodEnd = math.min(
        maxBin,
        bin + config.peakNeighborhoodBins,
      );
      var localMaximum = true;
      for (
        var neighbor = neighborhoodStart;
        neighbor <= neighborhoodEnd;
        neighbor++
      ) {
        if (neighbor == bin) continue;
        if (power[neighbor] > candidatePower ||
            (power[neighbor] == candidatePower && neighbor < bin)) {
          localMaximum = false;
          break;
        }
      }
      if (localMaximum) {
        candidates.add(_SpectralPeak(bin: bin, power: candidatePower));
      }
    }
    candidates.sort((left, right) {
      final byPower = right.power.compareTo(left.power);
      return byPower != 0 ? byPower : left.bin.compareTo(right.bin);
    });
    final selected = <_SpectralPeak>[];
    for (final candidate in candidates) {
      if (selected.any(
        (peak) =>
            (peak.bin - candidate.bin).abs() <=
            config.peakNeighborhoodBins,
      )) {
        continue;
      }
      selected.add(candidate);
      if (selected.length == config.peaksPerFrame) break;
    }
    selected.sort((left, right) => left.bin.compareTo(right.bin));
    return selected;
  }

  String _hashLandmark(int anchorBin, int targetBin, int deltaFrames) {
    final canonical = '${config.extractorRevision}|${config.sampleRateHz}|'
        '${config.fftSize}|$anchorBin|$targetBin|$deltaFrames';
    // 64 bits are compact enough for postings while the algorithm revision and
    // time-offset vote cluster make accidental collisions fail closed.
    return sha256.convert(utf8.encode(canonical)).toString().substring(0, 16);
  }

  int _samplesToMilliseconds(int sampleCount) =>
      ((sampleCount * 1000) / config.sampleRateHz).round();

  static Float64List _hann(int length) {
    final window = Float64List(length);
    if (length == 1) {
      window[0] = 1;
      return window;
    }
    for (var index = 0; index < length; index++) {
      window[index] =
          0.5 *
          (1 - math.cos((2 * math.pi * index) / (length - 1)));
    }
    return window;
  }
}

class _SpectralPeak {
  const _SpectralPeak({required this.bin, required this.power});

  final int bin;
  final double power;
}

class _PeakTarget {
  const _PeakTarget({required this.peak, required this.deltaFrames});

  final _SpectralPeak peak;
  final int deltaFrames;
}

String _normalizeText(String value) => value
    .replaceAll(RegExp(r'[\u0000-\u001F\u007F]'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim()
    .toLowerCase();

void _requireBounded(String value, String field, int maximumBytes) {
  final length = utf8.encode(value).length;
  if (value.trim().isEmpty || length > maximumBytes) {
    throw ArgumentError.value(
      value,
      field,
      'must contain 1..$maximumBytes UTF-8 bytes',
    );
  }
}

void _requireOptionalBounded(
  String? value,
  String field,
  int maximumBytes,
) {
  if (value == null) return;
  _requireBounded(value, field, maximumBytes);
}

void _requireUniqueBounded(
  List<String> values,
  String field,
  int maximumItems,
  int maximumBytes,
) {
  if (values.length > maximumItems) {
    throw ArgumentError('$field exceeds $maximumItems items');
  }
  final seen = <String>{};
  for (var index = 0; index < values.length; index++) {
    _requireBounded(values[index], '$field[$index]', maximumBytes);
    final normalized = _normalizeText(values[index]);
    if (!seen.add(normalized)) {
      throw ArgumentError('$field contains a duplicate value');
    }
  }
}
