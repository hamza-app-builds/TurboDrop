import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/video_player.dart';

VideoPlayerController make({bool pip = false}) => VideoPlayerController(
      videoId: 'v1',
      duration: const Duration(minutes: 10),
      platformSupportsPip: pip,
      audioTracks: const [
        MediaTrack(id: 'a-ar', kind: 'audio', language: 'ar'),
        MediaTrack(id: 'a-en', kind: 'audio', language: 'en', isDefault: true),
      ],
      subtitleTracks: const [
        MediaTrack(id: 's-ar', kind: 'subtitle', language: 'ar'),
      ],
      chapters: const [
        Chapter(title: 'بداية', start: Duration.zero),
        Chapter(title: 'وسط', start: Duration(minutes: 5)),
      ],
    );

void main() {
  test('play tick speed and completion', () {
    final p = make()..play();
    p.setSpeed(2.0);
    p.tick(const Duration(minutes: 1));
    expect(p.position, const Duration(minutes: 2));
    p.tick(const Duration(minutes: 10));
    expect(p.state, VideoState.completed);
    p.play();
    expect(p.position, Duration.zero);
  });

  test('invalid speed and tracks rejected, defaults chosen', () {
    final p = make();
    expect(p.audioTrackId, 'a-en');
    expect(p.setSpeed(3.0), isFalse);
    expect(p.selectAudioTrack('nope'), isFalse);
    expect(p.selectAudioTrack('a-ar'), isTrue);
    expect(p.selectSubtitleTrack(null), isTrue);
    expect(p.subtitleTrackId, isNull);
  });

  test('SRT and VTT parsing, malformed skipped', () {
    const srt = '1\n00:00:01,000 --> 00:00:03,500\nأهلا\n\n'
        'bad block\n\n2\n00:00:04.000 --> 00:00:05.000\n<b>عالم</b>\n';
    final cues = parseSubtitles(srt);
    expect(cues.length, 2);
    expect(cues.first.text, 'أهلا');
    expect(cues.last.text, 'عالم');
  });

  test('external subtitles active cue with offset clamp', () {
    final p = make();
    p.loadExternalSubtitles(
      '1\n00:00:10,000 --> 00:00:12,000\nسطر\n',
    );
    p.seekTo(const Duration(seconds: 11));
    expect(p.activeCue()?.text, 'سطر');
    p.setSubtitleOffset(const Duration(minutes: 5));
    expect(p.subtitleOffset, const Duration(seconds: 30));
    expect(p.activeCue(), isNull);
  });

  test('chapters current and next', () {
    final p = make();
    expect(p.currentChapter()?.title, 'بداية');
    expect(p.nextChapter(), isTrue);
    expect(p.position, const Duration(minutes: 5));
    expect(p.nextChapter(), isFalse);
  });

  test('A-B repeat loops and invalid rejected', () {
    final p = make()..play();
    expect(p.setAbRepeat(const Duration(seconds: 5),
        const Duration(seconds: 3)), isFalse);
    expect(p.setAbRepeat(const Duration(seconds: 10),
        const Duration(seconds: 20)), isTrue);
    p.seekTo(const Duration(seconds: 19));
    p.tick(const Duration(seconds: 2));
    expect(p.position, const Duration(seconds: 10));
  });

  test('gestures seek volume brightness and lock blocks', () {
    final p = make()..play();
    expect(
      p.applyGesture(zone: GestureZone.right, dx: 0, dy: 0, doubleTap: true),
      GestureAction.seek,
    );
    expect(p.position, const Duration(seconds: 10));
    expect(
      p.applyGesture(zone: GestureZone.right, dx: 0, dy: -100),
      GestureAction.volume,
    );
    expect(p.volume, 1.0);
    p.applyGesture(zone: GestureZone.left, dx: 0, dy: 100);
    expect(p.brightness, 0.5);
    p.setLocked(true);
    expect(
      p.applyGesture(zone: GestureZone.center, dx: 0, dy: 0, doubleTap: true),
      GestureAction.none,
    );
    p.seekTo(Duration.zero);
    expect(p.position, const Duration(seconds: 10));
  });

  test('PiP only with platform support while playing unlocked', () {
    expect(make().pipEligible, isFalse);
    final p = make(pip: true);
    expect(p.pipEligible, isFalse);
    p.play();
    expect(p.pipEligible, isTrue);
    p.setLocked(true);
    expect(p.pipEligible, isFalse);
  });

  test('resume snapshot restores and near-end restarts', () {
    final p = make();
    p.seekTo(const Duration(minutes: 3));
    p.setSpeed(1.5);
    final snap = p.resumeSnapshot();
    final q = make();
    expect(q.restoreResume(snap), isTrue);
    expect(q.position, const Duration(minutes: 3));
    expect(q.speed, 1.5);
    final end = {...snap, 'positionMs': 595000};
    expect(q.restoreResume(end), isTrue);
    expect(q.position, Duration.zero);
    expect(q.restoreResume({'videoId': 'other'}), isFalse);
  });

  test('buffering transitions only from playing', () {
    final p = make();
    p.setBuffering(true);
    expect(p.state, VideoState.stopped);
    p.play();
    p.setBuffering(true);
    expect(p.state, VideoState.buffering);
    p.setBuffering(false);
    expect(p.state, VideoState.playing);
  });
}