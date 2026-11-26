import 'package:audio_dashcam/src/models/playback_snapshot.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const original = PlaybackSnapshot(
    isLoaded: true,
    isPlaying: true,
    position: Duration(seconds: 12),
    duration: Duration(seconds: 30),
    currentIndex: 0,
    error: 'previous error',
  );

  test('empty snapshot has no stale playback state', () {
    const snapshot = PlaybackSnapshot.empty();
    expect(snapshot.isLoaded, isFalse);
    expect(snapshot.isPlaying, isFalse);
    expect(snapshot.position, Duration.zero);
    expect(snapshot.duration, Duration.zero);
    expect(snapshot.currentIndex, isNull);
    expect(snapshot.error, isNull);
  });

  test('omitted nullable fields are preserved', () {
    final updated = original.copyWith(isPlaying: false);
    expect(updated.currentIndex, 0);
    expect(updated.error, 'previous error');
    expect(updated.position, original.position);
    expect(updated.duration, original.duration);
    expect(updated.isLoaded, isTrue);
    expect(updated.isPlaying, isFalse);
  });

  test('index and error can be cleared independently', () {
    final noIndex = original.copyWith(currentIndex: null);
    expect(noIndex.currentIndex, isNull);
    expect(noIndex.error, original.error);
    final noError = original.copyWith(error: null);
    expect(noError.error, isNull);
    expect(noError.currentIndex, 0);
  });

  test('false, zero and empty string are explicit replacements', () {
    final updated = original.copyWith(
      isLoaded: false,
      isPlaying: false,
      position: Duration.zero,
      duration: Duration.zero,
      currentIndex: 0,
      error: '',
    );
    expect(updated.isLoaded, isFalse);
    expect(updated.isPlaying, isFalse);
    expect(updated.position, Duration.zero);
    expect(updated.duration, Duration.zero);
    expect(updated.currentIndex, 0);
    expect(updated.error, '');
  });

  test('chained updates do not mutate prior snapshots', () {
    final cleared = original.copyWith(currentIndex: null, error: null);
    final restored = cleared.copyWith(currentIndex: 2);
    expect(restored.currentIndex, 2);
    expect(restored.error, isNull);
    expect(cleared.currentIndex, isNull);
    expect(cleared.error, isNull);
    expect(original.currentIndex, 0);
    expect(original.error, 'previous error');
  });
}
