/// Point 17 — full music player (protocol unit, no platform calls).
///
/// Library grouping (artist/album), queue with deterministic shuffle and
/// repeat modes, playback state machine, resume positions, favorites,
/// sleep timer, equalizer presets with validated bands, playback speed,
/// and interruption policy (headphones unplugged, call, ducking). The
/// platform layer renders audio and supplies events; this unit decides,
/// so every rule is unit-testable. No track is invented: unknown
/// metadata stays explicitly unknown.
library;

enum RepeatMode { off, all, one }

enum PlaybackState { stopped, playing, paused, completed }

enum Interruption { headphonesUnplugged, callStarted, callEnded, duckStart, duckEnd }

class MusicTrack {
  const MusicTrack({
    required this.id,
    required this.title,
    required this.duration,
    this.artist,
    this.album,
    this.trackNumber,
    this.format,
  }) : assert(id != '');

  final String id;
  final String title;
  final Duration duration;
  final String? artist;
  final String? album;
  final int? trackNumber;
  final String? format;

  String get artistLabel => artist ?? 'فنان غير معروف';
  String get albumLabel => album ?? 'ألبوم غير معروف';
}

class MusicLibrary {
  MusicLibrary(List<MusicTrack> tracks)
      : tracks = List.unmodifiable(tracks);

  final List<MusicTrack> tracks;

  Map<String, List<MusicTrack>> byArtist() => _group((t) => t.artistLabel);
  Map<String, List<MusicTrack>> byAlbum() => _group((t) => t.albumLabel);

  Map<String, List<MusicTrack>> _group(String Function(MusicTrack) key) {
    final out = <String, List<MusicTrack>>{};
    for (final t in tracks) {
      out.putIfAbsent(key(t), () => []).add(t);
    }
    for (final list in out.values) {
      list.sort((a, b) {
        final n = (a.trackNumber ?? 1 << 30)
            .compareTo(b.trackNumber ?? 1 << 30);
        return n != 0 ? n : a.title.compareTo(b.title);
      });
    }
    return out;
  }

  List<MusicTrack> search(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    return tracks
        .where((t) =>
            t.title.toLowerCase().contains(q) ||
            t.artistLabel.toLowerCase().contains(q) ||
            t.albumLabel.toLowerCase().contains(q))
        .toList();
  }
}

/// 5-band equalizer, gains in dB clamped to a safe range.
class Equalizer {
  Equalizer(List<double> gainsDb)
      : gainsDb =
            List.unmodifiable(gainsDb.map((g) => g.clamp(-12.0, 12.0)));

  static const bandsHz = [60, 230, 910, 3600, 14000];
  final List<double> gainsDb;

  static final flat = Equalizer(const [0, 0, 0, 0, 0]);
  static final bass = Equalizer(const [6, 4, 0, -1, 0]);
  static final vocal = Equalizer(const [-2, 0, 4, 4, 1]);
  static final treble = Equalizer(const [0, -1, 0, 4, 6]);

  static Map<String, Equalizer> get presets => {
        'مسطح': flat,
        'باس': bass,
        'صوت بشري': vocal,
        'حاد': treble,
      };
}

class MusicPlayer {
  MusicPlayer({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  List<MusicTrack> _queue = const [];
  List<int> _order = const [];
  int _cursor = -1;
  PlaybackState _state = PlaybackState.stopped;
  RepeatMode repeat = RepeatMode.off;
  bool shuffle = false;
  double speed = 1.0;
  Equalizer equalizer = Equalizer.flat;
  DateTime? _sleepUntil;
  bool _ducked = false;

  final Set<String> _favorites = {};
  final Map<String, Duration> _resume = {};
  final Map<String, int> _playCounts = {};

  PlaybackState get state => _state;
  bool get isDucked => _ducked;
  MusicTrack? get current =>
      _cursor < 0 || _cursor >= _order.length ? null : _queue[_order[_cursor]];
  List<MusicTrack> get queue => List.unmodifiable(_queue);
  Set<String> get favorites => Set.unmodifiable(_favorites);
  int playCount(String id) => _playCounts[id] ?? 0;
  Duration resumePosition(String id) => _resume[id] ?? Duration.zero;

  void loadQueue(List<MusicTrack> tracks, {int startIndex = 0, int seed = 42}) {
    if (tracks.isEmpty) throw ArgumentError('queue must not be empty');
    if (startIndex < 0 || startIndex >= tracks.length) {
      throw ArgumentError('startIndex out of range');
    }
    _queue = List.of(tracks);
    _rebuildOrder(seed: seed, keepFirst: startIndex);
    _cursor = 0;
    _state = PlaybackState.paused;
  }

  void _rebuildOrder({int seed = 42, int? keepFirst}) {
    _order = List.generate(_queue.length, (i) => i);
    if (shuffle && _queue.length > 1) {
      // Deterministic LCG shuffle: same seed, same order, testable.
      var s = seed & 0x7fffffff;
      int next(int bound) {
        s = (s * 1103515245 + 12345) & 0x7fffffff;
        return s % bound;
      }

      for (var i = _order.length - 1; i > 0; i--) {
        final j = next(i + 1);
        final tmp = _order[i];
        _order[i] = _order[j];
        _order[j] = tmp;
      }
    }
    if (keepFirst != null) {
      _order.remove(keepFirst);
      _order.insert(0, keepFirst);
    }
  }

  void setShuffle(bool value, {int seed = 42}) {
    shuffle = value;
    final cur = current;
    _rebuildOrder(
        seed: seed,
        keepFirst: cur == null ? null : _queue.indexOf(cur));
    if (cur != null) _cursor = 0;
  }

  void setSpeed(double value) {
    if (value < 0.5 || value > 2.0) {
      throw ArgumentError('speed must be 0.5–2.0');
    }
    speed = value;
  }

  void play() {
    if (current == null) throw StateError('no queue loaded');
    _state = PlaybackState.playing;
    _playCounts[current!.id] = playCount(current!.id) + 1;
  }

  void pause({Duration? at}) {
    if (_state == PlaybackState.playing) _state = PlaybackState.paused;
    if (at != null && current != null) saveResume(current!.id, at);
  }

  void saveResume(String id, Duration position) {
    if (position <= Duration.zero) {
      _resume.remove(id);
    } else {
      _resume[id] = position;
    }
  }

  /// Advances; returns the next track or null when playback completes.
  MusicTrack? next({bool manual = false}) {
    if (current == null) return null;
    if (!manual && repeat == RepeatMode.one) return current;
    if (_cursor + 1 < _order.length) {
      _cursor++;
      return current;
    }
    if (repeat == RepeatMode.all && _order.isNotEmpty) {
      _cursor = 0;
      return current;
    }
    _state = PlaybackState.completed;
    return null;
  }

  MusicTrack? previous({Duration position = Duration.zero}) {
    if (current == null) return null;
    // Standard behavior: restart current if well into it.
    if (position > const Duration(seconds: 3)) return current;
    if (_cursor > 0) _cursor--;
    return current;
  }

  void toggleFavorite(String id) {
    _favorites.contains(id) ? _favorites.remove(id) : _favorites.add(id);
  }

  void setSleepTimer(Duration duration) {
    if (duration <= Duration.zero) throw ArgumentError('duration > 0');
    _sleepUntil = _clock().add(duration);
  }

  void cancelSleepTimer() => _sleepUntil = null;

  /// Call periodically / on track end. Returns true when sleep fired.
  bool checkSleepTimer() {
    if (_sleepUntil != null && !_clock().isBefore(_sleepUntil!)) {
      _sleepUntil = null;
      if (_state == PlaybackState.playing) _state = PlaybackState.paused;
      return true;
    }
    return false;
  }

  /// Interruption policy: unplug/call pause; duck lowers volume only.
  void onInterruption(Interruption event) {
    switch (event) {
      case Interruption.headphonesUnplugged:
      case Interruption.callStarted:
        if (_state == PlaybackState.playing) _state = PlaybackState.paused;
      case Interruption.callEnded:
        break; // never auto-resume into a call's aftermath blindly
      case Interruption.duckStart:
        _ducked = true;
      case Interruption.duckEnd:
        _ducked = false;
    }
  }

  double get effectiveVolume => _ducked ? 0.2 : 1.0;
}