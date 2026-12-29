import 'dart:io';

import 'foreground_transfer_state.dart';

/// Atomic durable store for [ForegroundTransferState] (TD-009).
///
/// Writes go to a sibling temp file, are flushed, then renamed over
/// the target, so a process kill mid-write leaves either the previous
/// complete state or the new one — never a torn file. A corrupt state
/// file fails closed on read and is left in place for inspection;
/// it is never silently discarded and treated as "no transfer".
class ForegroundTransferStateStore {
  ForegroundTransferStateStore({required this.file});

  final File file;

  Future<void> save(ForegroundTransferState state) async {
    final parent = file.parent;
    if (!await parent.exists()) await parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(await state.encode(), flush: true);
    await temporary.rename(file.path);
  }

  /// Null only when no state was ever persisted.
  Future<ForegroundTransferState?> load() async {
    if (!await file.exists()) return null;
    return ForegroundTransferState.decode(await file.readAsString());
  }

  Future<void> clear() async {
    if (await file.exists()) await file.delete();
    final temporary = File('${file.path}.tmp');
    if (await temporary.exists()) await temporary.delete();
  }
}
