/// Latest best-effort on-device speaker recognition result for the live HUD.
///
/// This is presentation state only, never an account-authentication assertion.
class VoiceRecognitionSnapshot {
  const VoiceRecognitionSnapshot({
    this.label,
    this.colorValue,
    this.similarity,
    this.observedAtUtc,
    this.isKnown = false,
  });

  const VoiceRecognitionSnapshot.unknown({this.similarity, this.observedAtUtc})
    : label = 'Unknown voice',
      colorValue = 0xFF66736F,
      isKnown = false;

  final String? label;
  final int? colorValue;
  final double? similarity;
  final DateTime? observedAtUtc;
  final bool isKnown;

  bool get isFresh {
    final observed = observedAtUtc;
    return observed != null &&
        DateTime.now().toUtc().difference(observed) <
            const Duration(seconds: 20);
  }
}
