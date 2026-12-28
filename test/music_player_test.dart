import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/music_player.dart';

MusicTrack t(String id, {String? artist, String? album, int? n}) =>
    MusicTrack(
      id: id,
      title: 'أغنية $id',
      duration: const Duration(minutes: 3),
      artist: artist,
      album: album,
      trackNumber: n,
    );

void main() {
  test('library groups by artist/album, unknown stays explicit', () {
    final lib = MusicLibrary([
      t('1', artist: 'أم كلثوم', album: 'الأطلال', n: 2),
      t('2', artist: 'أم كلثوم', album: 'الأطلال', n: 1),
      t('3'),
    ]);
    expect(lib.byArtist()['أم كلثوم']!.map((e) => e.id), ['2', '1']);
    expect(lib.byArtist().keys, contains('فنان غير معروف'));
    expect(lib.search('كلثوم').length, 2);
    expect(lib.search(''), isEmpty);
  });

  test('queue play/next completes without repeat', () {
    final p = MusicPlayer()..loadQueue([t('1'), t('2')]);
    p.play();
    expect(p.state, PlaybackState.playing);
    expect(p.next()!.id, '2');
    expect(p.next(), isNull);
    expect(p.state, PlaybackState.completed);
  });

  test('repeat one and all', () {
    final p = MusicPlayer()..loadQueue([t('1'), t('2')]);
    p.repeat = RepeatMode.one;
    expect(p.next()!.id, '1');
    expect(p.next(manual: true)!.id, '2');
    p.repeat = RepeatMode.all;
    expect(p.next()!.id, '1');
  });

  test('previous restarts when deep into track', () {
    final p = MusicPlayer()..loadQueue([t('1'), t('2')]);
    p.next(manual: true);
    expect(p.previous(position: const Duration(seconds: 30))!.id, '2');
    expect(p.previous()!.id, '1');
  });

  test('shuffle is deterministic and keeps current first', () {
    List<String> order() {
      final p = MusicPlayer()
        ..loadQueue([t('1'), t('2'), t('3'), t('4'), t('5')]);
      p.setShuffle(true, seed: 7);
      final ids = [p.current!.id];
      while (true) {
        final n = p.next(manual: true);
        if (n == null) break;
        ids.add(n.id);
      }
      return ids;
    }

    expect(order(), order());
    expect(order().first, '1');
    expect(order().toSet().length, 5);
  });

  test('favorites, resume, play counts', () {
    final p = MusicPlayer()..loadQueue([t('1')]);
    p.toggleFavorite('1');
    expect(p.favorites, contains('1'));
    p.toggleFavorite('1');
    expect(p.favorites, isEmpty);
    p.play();
    p.pause(at: const Duration(seconds: 45));
    expect(p.resumePosition('1'), const Duration(seconds: 45));
    expect(p.playCount('1'), 1);
    p.saveResume('1', Duration.zero);
    expect(p.resumePosition('1'), Duration.zero);
  });

  test('sleep timer pauses at expiry', () {
    var now = DateTime(2026, 12, 28, 22);
    final p = MusicPlayer(clock: () => now)..loadQueue([t('1')]);
    p.play();
    p.setSleepTimer(const Duration(minutes: 30));
    now = now.add(const Duration(minutes: 29));
    expect(p.checkSleepTimer(), isFalse);
    now = now.add(const Duration(minutes: 2));
    expect(p.checkSleepTimer(), isTrue);
    expect(p.state, PlaybackState.paused);
  });

  test('equalizer clamps and presets exist', () {
    expect(Equalizer([99, -99, 0, 0, 0]).gainsDb, [12, -12, 0, 0, 0]);
    expect(Equalizer.presets.keys,
        containsAll(['مسطح', 'باس', 'صوت بشري', 'حاد']));
  });

  test('speed bounds enforced', () {
    final p = MusicPlayer();
    p.setSpeed(1.5);
    expect(p.speed, 1.5);
    expect(() => p.setSpeed(3), throwsArgumentError);
  });

  test('interruptions pause or duck, never blind auto-resume', () {
    final p = MusicPlayer()..loadQueue([t('1')]);
    p.play();
    p.onInterruption(Interruption.duckStart);
    expect(p.effectiveVolume, 0.2);
    expect(p.state, PlaybackState.playing);
    p.onInterruption(Interruption.duckEnd);
    p.onInterruption(Interruption.headphonesUnplugged);
    expect(p.state, PlaybackState.paused);
    p.onInterruption(Interruption.callEnded);
    expect(p.state, PlaybackState.paused);
  });

  test('empty queue and bad index rejected', () {
    expect(() => MusicPlayer().loadQueue([]), throwsArgumentError);
    expect(() => MusicPlayer().loadQueue([t('1')], startIndex: 5),
        throwsArgumentError);
  });
}