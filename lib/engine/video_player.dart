/// Point 18 — full video player (protocol unit, no platform calls).
///
/// Playback state machine, speeds, internal/external subtitles (SRT/VTT
/// parsing, active cue, timing offset), audio/subtitle track choice,
/// chapters, resume positions, A-B repeat, gesture mapping (seek /
/// volume / brightness), screen lock, aspect modes and PiP eligibility.
/// The platform layer decodes frames and supplies tracks/events; this
/// unit decides, so every rule is unit-testable. No capability is
/// claimed without platform evidence: PiP, for example, is only
/// eligible when the platform reports support.
library;

enum VideoState { stopped, playing, paused, buffering, completed }

enum AspectMode { fit, fill, stretch, original }

enum GestureZone { left, center, right }

enum GestureAction { seek, volume, brightness, playPause, none }

class MediaTrack {
  const MediaTrack({
    required this.id,
    required this.kind,
    this.language,
    this.label,
    this.isDefault = false,
  }) : assert(id != '');

  final String id;
  final String kind; // 'audio' or 'subtitle'
  final String? language;
  final String? label;
  final bool isDefault;

  String get displayLabel =>
      label ?? language ?? (kind == 'audio' ? 'صوت' : 'ترجمة');
}

class Chapter {
  const Chapter({required this.title, required this.start});
  final String title;
  final Duration start;
}

class SubtitleCue {
  const SubtitleCue({
    required this.start,
    required this.end,
    required this.text,
  });
  final Duration start;
  final Duration end;
  final String text;
}

/// Parses SRT and WebVTT subtitle text into sorted cues. Malformed
/// blocks are skipped, never guessed; HTML tags in VTT are stripped.
List<SubtitleCue> parseSubtitles(String source) {
  final cues = <SubtitleCue>[];
  final blocks = source.replaceAll('\r\n', '\n').split('\n\n');
  final timing = RegExp(
    r'(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})\s*-->\s*'
    r'(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})',
  );
  Duration at(Match m, int o) => Duration(
        hours: int.parse(m.group(o)!),
        minutes: int.parse(m.group(o + 1)!),
        seconds: int.parse(m.group(o + 2)!),
        milliseconds: int.parse(m.group(o + 3)!.padRight(3, '0')),
      );
  for (final block in blocks) {
    final lines = block.trim().split('\n');
    final idx = lines.indexWhere((l) => timing.hasMatch(l));
    if (idx < 0) continue;
    final m = timing.firstMatch(lines[idx])!;
    final text = lines
        .sublist(idx + 1)
        .join('\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .trim();
    if (text.isEmpty) continue;
    final start = at(m, 1);
    final end = at(m, 5);
    if (end <= start) continue;
    cues.add(SubtitleCue(start: start, end: end, text: text));
  }
  cues.sort((a, b) => a.start.compareTo(b.start));
  return List.unmodifiable(cues);
}

class VideoPlayerController {
  VideoPlayerController({
    required this.videoId,
    required this.duration,
    this.audioTracks = const [],
    this.subtitleTracks = const [],
    this.chapters = const [],
    this.platformSupportsPip = false,
  }) {
    if (videoId.isEmpty) throw ArgumentError('videoId فارغ');
    if (duration <= Duration.zero) throw ArgumentError('مدة غير صالحة');
    _audioId = _defaultOf(audioTracks);
    _subtitleId = _defaultOf(subtitleTracks);
  }

  static const speeds = <double>[0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];

  final String videoId;
  final Duration duration;
  final List<MediaTrack> audioTracks;
  final List<MediaTrack> subtitleTracks;
  final List<Chapter> chapters;
  final bool platformSupportsPip;

  VideoState _state = VideoState.stopped;
  Duration _position = Duration.zero;
  double _speed = 1.0;
  double _volume = 1.0;
  double _brightness = 1.0;
  AspectMode _aspect = AspectMode.fit;
  bool _locked = false;
  String? _audioId;
  String? _subtitleId;
  List<SubtitleCue> _externalCues = const [];
  Duration _subtitleOffset = Duration.zero;
  Duration? _abStart;
  Duration? _abEnd;

  VideoState get state => _state;
  Duration get position => _position;
  double get speed => _speed;
  double get volume => _volume;
  double get brightness => _brightness;
  AspectMode get aspect => _aspect;
  bool get locked => _locked;
  String? get audioTrackId => _audioId;
  String? get subtitleTrackId => _subtitleId;
  Duration get subtitleOffset => _subtitleOffset;
  bool get pipEligible =>
      platformSupportsPip && _state == VideoState.playing && !_locked;

  static String? _defaultOf(List<MediaTrack> tracks) {
    for (final t in tracks) {
      if (t.isDefault) return t.id;
    }
    return tracks.isEmpty ? null : tracks.first.id;
  }

  void play() {
    if (_state == VideoState.completed) _position = Duration.zero;
    _state = VideoState.playing;
  }

  void pause() {
    if (_state == VideoState.playing || _state == VideoState.buffering) {
      _state = VideoState.paused;
    }
  }

  void setBuffering(bool buffering) {
    if (buffering && _state == VideoState.playing) {
      _state = VideoState.buffering;
    } else if (!buffering && _state == VideoState.buffering) {
      _state = VideoState.playing;
    }
  }

  /// Advances by measured platform time; returns true when A-B repeat
  /// or completion changed the position/state.
  bool tick(Duration elapsed) {
    if (_state != VideoState.playing || elapsed <= Duration.zero) {
      return false;
    }
    _position += Duration(
      microseconds: (elapsed.inMicroseconds * _speed).round(),
    );
    if (_abStart != null && _abEnd != null && _position >= _abEnd!) {
      _position = _abStart!;
      return true;
    }
    if (_position >= duration) {
      _position = duration;
      _state = VideoState.completed;
      return true;
    }
    return false;
  }

  void seekTo(Duration target) {
    if (_locked) return;
    _position = target < Duration.zero
        ? Duration.zero
        : (target > duration ? duration : target);
    if (_state == VideoState.completed && _position < duration) {
      _state = VideoState.paused;
    }
  }

  void seekBy(Duration delta) => seekTo(_position + delta);

  bool setSpeed(double value) {
    if (!speeds.contains(value)) return false;
    _speed = value;
    return true;
  }

  void setAspect(AspectMode mode) => _aspect = mode;
  void setLocked(bool locked) => _locked = locked;

  bool selectAudioTrack(String id) {
    if (!audioTracks.any((t) => t.id == id)) return false;
    _audioId = id;
    return true;
  }

  /// Null turns subtitles off.
  bool selectSubtitleTrack(String? id) {
    if (id == null) {
      _subtitleId = null;
      return true;
    }
    if (!subtitleTracks.any((t) => t.id == id)) return false;
    _subtitleId = id;
    return true;
  }

  void loadExternalSubtitles(String source) {
    _externalCues = parseSubtitles(source);
    _subtitleId = 'external';
  }

  void setSubtitleOffset(Duration offset) {
    const limit = Duration(seconds: 30);
    _subtitleOffset = offset < -limit
        ? -limit
        : (offset > limit ? limit : offset);
  }

  SubtitleCue? activeCue() {
    if (_subtitleId != 'external') return null;
    final at = _position - _subtitleOffset;
    for (final cue in _externalCues) {
      if (at >= cue.start && at < cue.end) return cue;
    }
    return null;
  }

  Chapter? currentChapter() {
    Chapter? current;
    for (final c in chapters) {
      if (_position >= c.start) current = c;
    }
    return current;
  }

  bool nextChapter() {
    for (final c in chapters) {
      if (c.start > _position + const Duration(seconds: 1)) {
        seekTo(c.start);
        return true;
      }
    }
    return false;
  }

  bool setAbRepeat(Duration start, Duration end) {
    if (start < Duration.zero || end <= start || end > duration) {
      return false;
    }
    _abStart = start;
    _abEnd = end;
    return true;
  }

  void clearAbRepeat() {
    _abStart = null;
    _abEnd = null;
  }

  /// Maps a gesture to an action and applies it. Locked screen ignores
  /// everything except unlock (handled by the UI long-press).
  GestureAction applyGesture({
    required GestureZone zone,
    required double dx,
    required double dy,
    bool doubleTap = false,
  }) {
    if (_locked) return GestureAction.none;
    if (doubleTap) {
      if (zone == GestureZone.center) {
        _state == VideoState.playing ? pause() : play();
        return GestureAction.playPause;
      }
      seekBy(Duration(seconds: zone == GestureZone.right ? 10 : -10));
      return GestureAction.seek;
    }
    if (dx.abs() > dy.abs() && dx.abs() > 8) {
      seekBy(Duration(seconds: (dx / 4).round()));
      return GestureAction.seek;
    }
    if (dy.abs() > 8) {
      final delta = -dy / 200;
      if (zone == GestureZone.left) {
        _brightness = (_brightness + delta).clamp(0.0, 1.0);
        return GestureAction.brightness;
      }
      if (zone == GestureZone.right) {
        _volume = (_volume + delta).clamp(0.0, 1.0);
        return GestureAction.volume;
      }
    }
    return GestureAction.none;
  }

  /// Resume snapshot; a nearly-finished video restarts instead.
  Map<String, Object?> resumeSnapshot() => {
        'videoId': videoId,
        'positionMs': _position.inMilliseconds,
        'speed': _speed,
        'audioTrackId': _audioId,
        'subtitleTrackId': _subtitleId,
        'subtitleOffsetMs': _subtitleOffset.inMilliseconds,
      };

  bool restoreResume(Map<String, Object?> snap) {
    if (snap['videoId'] != videoId) return false;
    final ms = snap['positionMs'];
    if (ms is! int) return false;
    final pos = Duration(milliseconds: ms);
    _position = (duration - pos) < const Duration(seconds: 10)
        ? Duration.zero
        : pos.clamp(Duration.zero, duration);
    final s = snap['speed'];
    if (s is num) setSpeed(s.toDouble());
    final a = snap['audioTrackId'];
    if (a is String) selectAudioTrack(a);
    final sub = snap['subtitleTrackId'];
    if (sub is String) selectSubtitleTrack(sub);
    final off = snap['subtitleOffsetMs'];
    if (off is int) setSubtitleOffset(Duration(milliseconds: off));
    _state = VideoState.paused;
    return true;
  }
}

extension on Duration {
  Duration clamp(Duration lo, Duration hi) =>
      this < lo ? lo : (this > hi ? hi : this);
}