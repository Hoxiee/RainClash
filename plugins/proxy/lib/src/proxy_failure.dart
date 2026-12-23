/// Why the system proxy could not be changed.
final class ProxyFailure {
  final String reason;

  const ProxyFailure(this.reason);

  @override
  String toString() => reason;
}
