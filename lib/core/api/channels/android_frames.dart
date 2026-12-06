import 'package:rainclash/core/api/channels/ffi_channel.dart';
import 'package:rainclash/core/api/frame_channel.dart';

/// Android frames go through Concord's FFI session.
///
/// The channel is opened here, so a caller that only waits for a session sees
/// a real generation instead of a timeout. The Go core speaks the legacy
/// method protocol and never takes this path.
SessionFrameChannel createAndroidFrames({
  ConcordLibrary Function()? library,
  void Function(int session)? onSession,
}) {
  final channel = FfiFrameChannel(library: library, onSession: onSession);
  channel.connect();
  return channel;
}
