import '../models/models.dart';
import '../vpn/vpn_service.dart';

/// Builds and compares Android [VpnRequest] payloads from a [NetworkConfig]
/// and live [InstanceStatus].
abstract final class VpnRequestBuilder {
  static VpnRequest build(
    NetworkConfig config,
    InstanceStatus status, {
    bool bypassLan = true,
    String splitMode = 'all',
    List<String> splitPackages = const <String>[],
  }) {
    final rawIp = status.virtualIp?.trim() ?? '';
    final slash = rawIp.indexOf('/');
    final ip = slash < 0 ? rawIp : rawIp.substring(0, slash).trim();
    final embeddedPrefix = slash < 0
        ? null
        : int.tryParse(rawIp.substring(slash + 1).trim());
    final prefix =
        embeddedPrefix ??
        status.virtualIpPrefixLength ??
        (config.dhcp ? 24 : config.networkLength);
    final ipv4Cidr = '$ip/$prefix';

    final routes = <String>{};
    if (prefix > 0 && prefix < 32) {
      final subnet = maskedIpv4Cidr(ip, prefix);
      if (subnet != null) routes.add(subnet);
    }
    for (final cidr in status.remoteProxyCidrs) {
      final normalized = normalizeIpv4Cidr(cidr);
      if (normalized != null) routes.add(normalized);
    }
    for (final cidr in config.manualRoutes) {
      final normalized = normalizeIpv4Cidr(cidr);
      if (normalized != null) routes.add(normalized);
    }
    if (config.exitNodes.isNotEmpty) {
      routes.add('0.0.0.0/0');
    }
    if (config.enableMagicDns) {
      routes.add('100.100.100.101/32');
    }
    final sortedRoutes = routes.toList()..sort();

    return VpnRequest(
      ipv4Cidr: ipv4Cidr,
      ipv6Cidr: config.disableIpv6 ? null : 'fd00::1/128',
      routes: sortedRoutes,
      dns: config.enableMagicDns
          ? const <String>['100.100.100.101']
          : const <String>[],
      mtu: config.mtu ?? 1300,
      session: config.networkName,
      instanceId: status.instanceId.isNotEmpty ? status.instanceId : null,
      bypassLan: bypassLan,
      splitMode: splitMode,
      disallowedApplications: splitMode == 'exclude'
          ? List<String>.unmodifiable(splitPackages)
          : const <String>[],
      allowedApplications: splitMode == 'include'
          ? List<String>.unmodifiable(splitPackages)
          : const <String>[],
    );
  }

  static bool equals(VpnRequest a, VpnRequest b) {
    if (a.ipv4Cidr != b.ipv4Cidr ||
        a.ipv6Cidr != b.ipv6Cidr ||
        a.mtu != b.mtu ||
        a.session != b.session ||
        a.bypassLan != b.bypassLan ||
        a.splitMode != b.splitMode ||
        a.routes.length != b.routes.length ||
        a.dns.length != b.dns.length ||
        a.disallowedApplications.length != b.disallowedApplications.length ||
        a.allowedApplications.length != b.allowedApplications.length) {
      return false;
    }
    for (var i = 0; i < a.routes.length; i++) {
      if (a.routes[i] != b.routes[i]) return false;
    }
    for (var i = 0; i < a.dns.length; i++) {
      if (a.dns[i] != b.dns[i]) return false;
    }
    for (var i = 0; i < a.disallowedApplications.length; i++) {
      if (a.disallowedApplications[i] != b.disallowedApplications[i]) return false;
    }
    for (var i = 0; i < a.allowedApplications.length; i++) {
      if (a.allowedApplications[i] != b.allowedApplications[i]) return false;
    }
    return true;
  }

  static String? maskedIpv4Cidr(String ip, int prefix) =>
      normalizeIpv4Cidr('$ip/$prefix');

  static String? normalizeIpv4Cidr(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.contains(':')) return null;
    final slash = trimmed.indexOf('/');
    final address = (slash < 0 ? trimmed : trimmed.substring(0, slash)).trim();
    final prefix = slash < 0
        ? 32
        : int.tryParse(trimmed.substring(slash + 1).trim());
    if (prefix == null || prefix < 0 || prefix > 32) return null;
    final parts = address.split('.');
    if (parts.length != 4) return null;
    var ipInt = 0;
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return null;
      ipInt = (ipInt << 8) | octet;
    }
    final mask = prefix == 0 ? 0 : (0xffffffff << (32 - prefix)) & 0xffffffff;
    final network = ipInt & mask;
    final maskedIp =
        '${(network >> 24) & 0xff}.${(network >> 16) & 0xff}.'
        '${(network >> 8) & 0xff}.${network & 0xff}';
    return '$maskedIp/$prefix';
  }
}
