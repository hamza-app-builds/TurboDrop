import 'local_network_policy.dart';

/// Point 8 — zero mobile-data guard.
///
/// Protocol layer only: the platform layer must (a) bind every transfer
/// socket to the approved local interface (Android Network.bindSocket /
/// iOS NWInterface), (b) feed real path snapshots on every network change,
/// and (c) feed measured per-interface byte counters. This guard refuses
/// to start, and latches a hard stop, the moment any of that evidence is
/// missing or shows a cellular / unknown / unbound path. It never claims
/// "zero data" without a measured counter reading exactly zero.
enum TransportInterfaceKind {
  wifi,
  ethernet,
  wifiDirect,
  hotspot,
  loopback,
  cellular,
  vpn,
  unknown,
}

enum ZeroDataAction { allow, stop }

class NetworkPathSnapshot {
  const NetworkPathSnapshot({
    required this.kind,
    required this.interfaceName,
    required this.localAddress,
    required this.boundToInterface,
    required this.at,
    this.isMetered,
  });

  final TransportInterfaceKind kind;
  final String interfaceName;
  final String localAddress;

  /// True only when the platform confirms sockets are bound to this
  /// interface, so the OS cannot reroute traffic over cellular.
  final bool boundToInterface;
  final DateTime at;

  /// Null = unmeasured. A metered local path is refused: it may be a
  /// tethered phone burning someone's bundle.
  final bool? isMetered;
}

class ZeroDataDecision {
  const ZeroDataDecision(this.action, this.code, this.reasonAr);
  final ZeroDataAction action;
  final String code;
  final String reasonAr;
  bool get allowed => action == ZeroDataAction.allow;
}

class ZeroDataProof {
  const ZeroDataProof({
    required this.measured,
    required this.cellularBytes,
    required this.localBytes,
    required this.stopCode,
  });
  final bool measured;
  final int cellularBytes;
  final int localBytes;
  final String? stopCode;

  /// The only honest "zero bundle" claim: measured, and exactly zero.
  bool get zeroDataProven => measured && cellularBytes == 0;
}

class ZeroDataGuard {
  ZeroDataGuard({this.maxPathAge = const Duration(seconds: 15)});

  final Duration maxPathAge;

  String? _sessionId;
  String? _peerAddress;
  String? _approvedInterface;
  DateTime? _lastPathAt;
  String? _stopCode;
  int _localBytes = 0;
  int _cellularBytes = 0;
  bool _cellularMeasured = false;

  bool get running => _sessionId != null && _stopCode == null;
  bool get stopped => _stopCode != null;

  static const _allowedKinds = {
    TransportInterfaceKind.wifi,
    TransportInterfaceKind.ethernet,
    TransportInterfaceKind.wifiDirect,
    TransportInterfaceKind.hotspot,
    TransportInterfaceKind.loopback,
  };

  ZeroDataDecision _validate(String peer, NetworkPathSnapshot path) {
    if (!_allowedKinds.contains(path.kind)) {
      return ZeroDataDecision(
        ZeroDataAction.stop,
        path.kind == TransportInterfaceKind.cellular
            ? 'cellular_path'
            : 'non_local_path',
        'المسار الحالي ليس شبكة محلية مؤكدة، فتوقف النقل لحماية الباقة.',
      );
    }
    if (path.interfaceName.trim().isEmpty || !path.boundToInterface) {
      return const ZeroDataDecision(
        ZeroDataAction.stop,
        'unbound_socket',
        'الاتصال غير مربوط بواجهة محلية، فقد يتسرب للباقة، فتوقف النقل.',
      );
    }
    if (path.isMetered == true) {
      return const ZeroDataDecision(
        ZeroDataAction.stop,
        'metered_path',
        'الشبكة الحالية محسوبة بالباقة، فتوقف النقل.',
      );
    }
    if (!LocalNetworkPolicy.isLocalTransferAddress(peer) ||
        !LocalNetworkPolicy.isLocalTransferAddress(path.localAddress)) {
      return const ZeroDataDecision(
        ZeroDataAction.stop,
        'non_local_address',
        'عنوان الطرف الآخر ليس عنوانًا محليًا، فتوقف النقل.',
      );
    }
    return const ZeroDataDecision(
      ZeroDataAction.allow,
      'ok',
      'مسار محلي مربوط ومؤكد.',
    );
  }

  /// Starts a guarded session. Refuses (and does not start) on any doubt.
  ZeroDataDecision begin({
    required String sessionId,
    required String peerAddress,
    required NetworkPathSnapshot path,
  }) {
    if (sessionId.trim().isEmpty) {
      return const ZeroDataDecision(
        ZeroDataAction.stop,
        'bad_session',
        'جلسة غير صالحة.',
      );
    }
    final decision = _validate(peerAddress, path);
    if (!decision.allowed) return decision;
    _sessionId = sessionId;
    _peerAddress = peerAddress;
    _approvedInterface = path.interfaceName;
    _lastPathAt = path.at;
    _stopCode = null;
    _localBytes = 0;
    _cellularBytes = 0;
    _cellularMeasured = false;
    return decision;
  }

  ZeroDataDecision _latch(ZeroDataDecision decision) {
    _stopCode = decision.code;
    return decision;
  }

  /// Feed on every OS network-change callback. Any loss or reroute of the
  /// approved local path stops immediately and latches: resuming needs a
  /// fresh [begin] after re-pairing checks, never a silent continuation.
  ZeroDataDecision onPathChange(NetworkPathSnapshot? path) {
    if (_sessionId == null) {
      return const ZeroDataDecision(
        ZeroDataAction.stop,
        'no_session',
        'لا توجد جلسة نقل نشطة.',
      );
    }
    if (_stopCode != null) {
      return ZeroDataDecision(
        ZeroDataAction.stop,
        _stopCode!,
        'النقل متوقف لحماية الباقة ويحتاج بدءًا جديدًا مؤكدًا.',
      );
    }
    if (path == null) {
      return _latch(const ZeroDataDecision(
        ZeroDataAction.stop,
        'local_path_lost',
        'فُقد المسار المحلي، فتوقف النقل فورًا قبل أي تسرب للباقة.',
      ));
    }
    final decision = _validate(_peerAddress!, path);
    if (!decision.allowed) return _latch(decision);
    if (path.interfaceName != _approvedInterface) {
      return _latch(const ZeroDataDecision(
        ZeroDataAction.stop,
        'interface_changed',
        'تغيرت واجهة الشبكة أثناء النقل، فتوقف للتحقق من جديد.',
      ));
    }
    _lastPathAt = path.at;
    return decision;
  }

  /// A path snapshot that stops arriving is treated as a lost path.
  ZeroDataDecision checkFresh(DateTime now) {
    if (!running) {
      return ZeroDataDecision(
        ZeroDataAction.stop,
        _stopCode ?? 'no_session',
        'لا توجد جلسة نقل نشطة.',
      );
    }
    if (now.difference(_lastPathAt!) > maxPathAge) {
      return _latch(const ZeroDataDecision(
        ZeroDataAction.stop,
        'path_stale',
        'انقطع تأكيد المسار المحلي، فتوقف النقل احتياطًا.',
      ));
    }
    return const ZeroDataDecision(
      ZeroDataAction.allow,
      'ok',
      'المسار المحلي مؤكد حديثًا.',
    );
  }

  /// Records measured byte counters. Any measured cellular byte is a
  /// violation: stop now, and the proof can never claim zero afterwards.
  ZeroDataDecision recordBytes({
    required int localBytesDelta,
    int? cellularBytesDelta,
  }) {
    if (!running) {
      return ZeroDataDecision(
        ZeroDataAction.stop,
        _stopCode ?? 'no_session',
        'لا توجد جلسة نقل نشطة.',
      );
    }
    if (localBytesDelta < 0 ||
        (cellularBytesDelta != null && cellularBytesDelta < 0)) {
      return _latch(const ZeroDataDecision(
        ZeroDataAction.stop,
        'bad_counter',
        'عداد بايتات غير صالح، فتوقف النقل للتحقق.',
      ));
    }
    _localBytes += localBytesDelta;
    if (cellularBytesDelta != null) {
      _cellularMeasured = true;
      _cellularBytes += cellularBytesDelta;
      if (_cellularBytes > 0) {
        return _latch(const ZeroDataDecision(
          ZeroDataAction.stop,
          'cellular_bytes_detected',
          'رُصدت بايتات على الباقة، فتوقف النقل فورًا.',
        ));
      }
    }
    return const ZeroDataDecision(
      ZeroDataAction.allow,
      'ok',
      'لا بايتات باقة مرصودة.',
    );
  }

  ZeroDataProof proof() => ZeroDataProof(
        measured: _cellularMeasured,
        cellularBytes: _cellularBytes,
        localBytes: _localBytes,
        stopCode: _stopCode,
      );

  void end() {
    _sessionId = null;
    _peerAddress = null;
    _approvedInterface = null;
    _lastPathAt = null;
    _stopCode = null;
  }
}