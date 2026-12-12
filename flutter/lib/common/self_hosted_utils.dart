import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Color;

import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';

import '../common.dart';

const String kOptionCustomRendezvousServer = 'custom-rendezvous-server';
const String kOptionIdServerAlias = 'id-server';
const String kDefaultDirectAccessPort = '21118';

/// Unified self-hosted status colors derived from RustDesk's existing
/// ready/error palette plus a calm neutral slate for unconfigured state.
const Color kColorStatusReady = Color(0xFF32BEA6);
const Color kColorStatusError = Color(0xFFE04F5F);
const Color kColorStatusNeutral = Color(0xFF64748B);

/// Active connection-mode filter for Recent / Favorites peer lists.
enum PeerConnectionModeFilter {
  all,
  id,
  lanIp,
}

/// High-level self-hosted server status distinguishing unconfigured ID server
/// (where LAN Direct remains available) from actual network errors.
enum ServerOnlineState {
  serviceStopped,
  unconfigured,
  connecting,
  ready,
  error,
}

/// Result of parsing a pasted server config payload (3-line EN/ZH text, JSON,
/// or legacy encoded RustDesk server string).
class ServerConfigParseResult {
  final ServerConfig? config;
  final String? errorKey;
  final int matchedFieldCount;

  const ServerConfigParseResult._({
    this.config,
    this.errorKey,
    this.matchedFieldCount = 0,
  });

  const ServerConfigParseResult.ok(
    ServerConfig config, {
    required int matchedFieldCount,
  }) : this._(config: config, matchedFieldCount: matchedFieldCount);

  const ServerConfigParseResult.error(String errorKey)
      : this._(errorKey: errorKey);

  bool get isOk => config != null;
}

/// Returns true when the active app language (or OS locale if Default) is Chinese.
bool isChineseLocale({String? appLang, String? systemLocale}) {
  String lang = (appLang ?? '').trim().toLowerCase();
  if (appLang == null) {
    try {
      lang = bind.mainGetLocalOption(key: kCommConfKeyLang).trim().toLowerCase();
    } catch (_) {
      lang = '';
    }
  }
  if (lang.isNotEmpty) {
    return lang == 'cn' ||
        lang == 'tw' ||
        lang.startsWith('zh');
  }
  final sys = (systemLocale ?? localeName).trim().toLowerCase();
  return sys.startsWith('zh');
}

/// Lightweight EN/ZH localization helper for RustDeskX self-hosted UI strings
/// without modifying Rust lang tables in `src/`.
String selfHostedText(
  String en,
  String zh, {
  String? appLang,
  String? systemLocale,
}) {
  return isChineseLocale(appLang: appLang, systemLocale: systemLocale)
      ? zh
      : en;
}

/// Resolves the user-facing online status state, separating an unconfigured
/// `ID Server` from a real connection error.
ServerOnlineState resolveServerOnlineState({
  required bool serviceStopped,
  required bool idServerConfigured,
  required SvcStatus svcStatus,
}) {
  if (serviceStopped) {
    return ServerOnlineState.serviceStopped;
  }
  if (!idServerConfigured) {
    return ServerOnlineState.unconfigured;
  }
  switch (svcStatus) {
    case SvcStatus.connecting:
      return ServerOnlineState.connecting;
    case SvcStatus.ready:
      return ServerOnlineState.ready;
    case SvcStatus.notReady:
      return ServerOnlineState.error;
  }
}

/// Reads the configured ID server host synchronously.
String getConfiguredIdServerSync() {
  try {
    final custom =
        bind.mainGetOptionSync(key: kOptionCustomRendezvousServer).trim();
    if (custom.isNotEmpty) return custom;
    final alias = bind.mainGetOptionSync(key: kOptionIdServerAlias).trim();
    return alias;
  } catch (_) {
    return '';
  }
}

/// Reads the configured ID server host asynchronously.
Future<String> getConfiguredIdServerAsync() async {
  try {
    final custom =
        (await bind.mainGetOption(key: kOptionCustomRendezvousServer)).trim();
    if (custom.isNotEmpty) return custom;
    final alias = (await bind.mainGetOption(key: kOptionIdServerAlias)).trim();
    return alias;
  } catch (_) {
    return '';
  }
}

bool isIdServerConfiguredSync() => getConfiguredIdServerSync().isNotEmpty;

Future<bool> isIdServerConfiguredAsync() async =>
    (await getConfiguredIdServerAsync()).isNotEmpty;

/// Strips accidental URL scheme prefixes (`http://`, `https://`, `ws://`,
/// `wss://`, `tcp://`), wrapping quotes/backticks, trailing path components,
/// and trailing slashes from a server host value until fixed point.
String sanitizeServerHost(String raw) {
  var value = raw.trim();
  while (value.isNotEmpty) {
    final prev = value;
    value = _stripWrappingQuotes(value);
    value = value.replaceFirst(
      RegExp(r'^(?:https?|wss?|tcp)://', caseSensitive: false),
      '',
    );
    final slashIdx = value.indexOf('/');
    if (slashIdx > 0) {
      value = value.substring(0, slashIdx);
    }
    while (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    value = value.trim();
    if (value == prev) {
      break;
    }
  }
  return value;
}

/// Sanitizes a pasted Ed25519 public key value.
String sanitizeServerKey(String raw) => _stripWrappingQuotes(raw.trim());

String _stripWrappingQuotes(String input) {
  var value = input.trim();
  while (value.length >= 2) {
    final first = value[0];
    final last = value[value.length - 1];
    if ((first == '"' && last == '"') ||
        (first == "'" && last == "'") ||
        (first == '`' && last == '`') ||
        (first == '*' && last == '*')) {
      value = value.substring(1, value.length - 1).trim();
    } else {
      break;
    }
  }
  return value;
}

/// Parses pasted server configuration from:
/// 1. JSON (`{"host":...,"relay":...,"key":...}` or `id_server`/`relay_server`/`key`),
/// 2. 3-line key-value text (English `ID Server:` / `Relay Server:` / `Key:` and
///    Chinese `ID 服务器:` / `中继服务器:` / `Key:` / `公钥:` / `密钥:`),
/// 3. Legacy RustDesk reversed-base64 encoded server string.
ServerConfigParseResult parseServerConfigText(String? rawInput) {
  final text = rawInput?.trim() ?? '';
  if (text.isEmpty) {
    return const ServerConfigParseResult.error('empty');
  }

  // 1. Try JSON object first.
  if (text.startsWith('{')) {
    final jsonResult = _tryParseServerConfigJson(text);
    if (jsonResult != null) {
      return jsonResult;
    }
  }

  // 2. Try key-value lines (English / Chinese, tolerant of extra banner lines).
  final kvResult = _tryParseServerConfigKeyValue(text);
  if (kvResult != null) {
    return kvResult;
  }

  // 3. Try legacy RustDesk reversed-base64 encoded JSON string.
  final legacyResult = _tryParseLegacyEncodedServerConfig(text);
  if (legacyResult != null) {
    return legacyResult;
  }

  return const ServerConfigParseResult.error('invalid');
}

ServerConfigParseResult? _tryParseServerConfigJson(String text) {
  try {
    final decoded = jsonDecode(text);
    if (decoded is! Map) return null;
    final map = <String, dynamic>{};
    decoded.forEach((k, v) {
      map[k.toString().trim().toLowerCase()] = v;
    });

    String readFirst(List<String> keys) {
      for (final k in keys) {
        if (map.containsKey(k) && map[k] != null) {
          return map[k].toString();
        }
      }
      return '';
    }

    final hasIdKey = const [
      'host',
      'id_server',
      'idserver',
      'id-server',
      'custom-rendezvous-server',
      'rendezvous_server',
    ].any(map.containsKey);
    final hasRelayKey = const [
      'relay',
      'relay_server',
      'relayserver',
      'relay-server',
    ].any(map.containsKey);
    final hasKeyField = const [
      'key',
      'public_key',
      'pubkey',
      'public-key',
    ].any(map.containsKey);

    if (!hasIdKey && !hasRelayKey && !hasKeyField) {
      return null;
    }

    final idServer = sanitizeServerHost(readFirst(const [
      'host',
      'id_server',
      'idserver',
      'id-server',
      'custom-rendezvous-server',
      'rendezvous_server',
    ]));
    final relayServer = sanitizeServerHost(readFirst(const [
      'relay',
      'relay_server',
      'relayserver',
      'relay-server',
    ]));
    final key = sanitizeServerKey(readFirst(const [
      'key',
      'public_key',
      'pubkey',
      'public-key',
    ]));

    final matched = (idServer.isNotEmpty ? 1 : 0) +
        (relayServer.isNotEmpty ? 1 : 0) +
        (key.isNotEmpty ? 1 : 0);
    if (matched == 0) {
      return const ServerConfigParseResult.error('empty_fields');
    }
    return ServerConfigParseResult.ok(
      ServerConfig(
        idServer: idServer,
        relayServer: relayServer,
        key: key,
      ),
      matchedFieldCount: matched,
    );
  } catch (_) {
    return null;
  }
}

ServerConfigParseResult? _tryParseServerConfigKeyValue(String text) {
  String idServer = '';
  String relayServer = '';
  String key = '';
  var recognizedLabels = 0;

  final lines = const LineSplitter().convert(text);
  final nonEmptyLines =
      lines.map((l) => l.trim()).where((l) => l.isNotEmpty).toList();

  // Avoid misparsing a bare single-line `host:21116` endpoint as `host = 21116`.
  if (nonEmptyLines.length == 1) {
    final single = nonEmptyLines.first;
    final bareMatch = RegExp(r'^([A-Za-z0-9._-]+):(\d{1,5})$').firstMatch(single);
    if (bareMatch != null && isValidPortString(bareMatch.group(2)!)) {
      final endpoint = sanitizeServerHost(single);
      if (endpoint.isNotEmpty) {
        return ServerConfigParseResult.ok(
          ServerConfig(idServer: endpoint),
          matchedFieldCount: 1,
        );
      }
    }
  }

  for (final rawLine in lines) {
    var line = rawLine.trim();
    if (line.isEmpty) continue;
    // Strip common markdown/shell list prefixes like "- ", "* ", "> ", "1. ", "2) ".
    line = line.replaceFirst(RegExp(r'^(?:[-*•>]+|\d+[.)])\s*'), '');
    // Strip markdown bold/code wrappers around the entire line.
    line = line.replaceAll('**', '');

    final sepMatch = RegExp(r'[:：]').firstMatch(line);
    if (sepMatch == null) continue;

    final rawLabel = line.substring(0, sepMatch.start).trim();
    final rawValue = line.substring(sepMatch.end).trim();
    final normalizedLabel = rawLabel
        .toLowerCase()
        .replaceAll(RegExp(r'[\s_\-\*`]+'), '');

    if (_isIdServerLabel(normalizedLabel)) {
      recognizedLabels++;
      final parsed = sanitizeServerHost(rawValue);
      if (parsed.isNotEmpty) {
        idServer = parsed;
      }
    } else if (_isRelayServerLabel(normalizedLabel)) {
      recognizedLabels++;
      final parsed = sanitizeServerHost(rawValue);
      if (parsed.isNotEmpty) {
        relayServer = parsed;
      }
    } else if (_isKeyLabel(normalizedLabel)) {
      recognizedLabels++;
      final parsed = sanitizeServerKey(rawValue);
      if (parsed.isNotEmpty) {
        key = parsed;
      }
    }
  }

  if (recognizedLabels == 0) return null;

  final matched = (idServer.isNotEmpty ? 1 : 0) +
      (relayServer.isNotEmpty ? 1 : 0) +
      (key.isNotEmpty ? 1 : 0);
  if (matched == 0) {
    return const ServerConfigParseResult.error('empty_fields');
  }
  return ServerConfigParseResult.ok(
    ServerConfig(
      idServer: idServer,
      relayServer: relayServer,
      key: key,
    ),
    matchedFieldCount: matched,
  );
}

bool _isIdServerLabel(String normalized) {
  return normalized == 'idserver' ||
      normalized == 'id服务器' ||
      normalized == 'rendezvousserver' ||
      normalized == 'customrendezvousserver' ||
      normalized == 'host';
}

bool _isRelayServerLabel(String normalized) {
  return normalized == 'relayserver' ||
      normalized == '中继服务器' ||
      normalized == 'relay服务器' ||
      normalized == 'relay';
}

bool _isKeyLabel(String normalized) {
  return normalized == 'key' ||
      normalized == 'publickey' ||
      normalized == 'pubkey' ||
      normalized == '公钥' ||
      normalized == '密钥';
}

ServerConfigParseResult? _tryParseLegacyEncodedServerConfig(String text) {
  try {
    final reversed = text.split('').reversed.join('');
    final bytes = base64Url.decode(base64Url.normalize(reversed));
    final decoded = utf8.decode(bytes, allowMalformed: true).trim();
    if (!decoded.startsWith('{')) return null;
    return _tryParseServerConfigJson(decoded);
  } catch (_) {
    try {
      final reversed = text.split('').reversed.join('');
      final bytes = base64Decode(base64.normalize(reversed));
      final decoded = utf8.decode(bytes, allowMalformed: true).trim();
      if (!decoded.startsWith('{')) return null;
      return _tryParseServerConfigJson(decoded);
    } catch (_) {
      return null;
    }
  }
}

/// Validates a TCP/UDP port string in the range `1..65535` (strict ASCII digits).
bool isValidPortString(String portStr) {
  final trimmed = portStr.trim();
  if (!RegExp(r'^\d+$').hasMatch(trimmed)) return false;
  final port = int.tryParse(trimmed);
  return port != null && port >= 1 && port <= 65535;
}

/// Detects whether [raw] represents a direct IP endpoint:
/// - IPv4 (`192.168.1.10`)
/// - IPv4 with port (`192.168.1.10:21118`)
/// - Bare IPv6 (`fe80::1`, `2001:db8::1`, `::1`)
/// - Bracketed IPv6 (`[2001:db8::1]`, `[::1]:21118`, `[fe80::1%en0]:21118`)
bool isDirectIpAddress(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return false;

  // Reject whitespace inside the target address (e.g. formatted RustDesk IDs).
  if (RegExp(r'\s').hasMatch(trimmed)) return false;

  // Bracketed IPv6 with optional :port -> [addr] or [addr]:port
  if (trimmed.startsWith('[')) {
    final closeIdx = trimmed.indexOf(']');
    if (closeIdx <= 1) return false;
    final hostPart = trimmed.substring(1, closeIdx);
    final rest = trimmed.substring(closeIdx + 1);
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) return false;
      if (!isValidPortString(rest.substring(1))) return false;
    }
    return _isValidIpv6(hostPart);
  }

  // Bare IPv6 with zone id (e.g. fe80::1%en0) — must run before
  // InternetAddress.tryParse, which accepts a trailing empty '%' scope.
  if (trimmed.contains('%')) {
    return trimmed.contains(':') && _isValidIpv6(trimmed);
  }

  // Plain IPv4 or bare IPv6
  final direct = InternetAddress.tryParse(trimmed);
  if (direct != null) {
    return true;
  }

  // IPv4:port (single colon, valid IPv4 + valid port)
  final firstColon = trimmed.indexOf(':');
  final lastColon = trimmed.lastIndexOf(':');
  if (firstColon > 0 && firstColon == lastColon) {
    final hostPart = trimmed.substring(0, firstColon);
    final portPart = trimmed.substring(firstColon + 1);
    if (!isValidPortString(portPart)) return false;
    final parsed = InternetAddress.tryParse(hostPart);
    return parsed != null && parsed.type == InternetAddressType.IPv4;
  }

  return false;
}

bool _isValidIpv6(String host) {
  if (host.isEmpty) return false;
  final zoneIdx = host.indexOf('%');
  final addrOnly = zoneIdx >= 0 ? host.substring(0, zoneIdx) : host;
  if (zoneIdx >= 0) {
    final zone = host.substring(zoneIdx + 1);
    if (!RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(zone)) return false;
  }
  final parsed = InternetAddress.tryParse(addrOnly);
  return parsed != null && parsed.type == InternetAddressType.IPv6;
}

/// Returns true if [peer] connects via a direct IP / IP:Port address rather
/// than a rendezvous Remote ID.
bool isLanIpPeer(Peer peer) => isDirectIpAddress(peer.id);

/// Filters [peers] by [filter] (`all`, `id`, or `lanIp`).
List<Peer> filterPeersByConnectionMode(
  List<Peer> peers,
  PeerConnectionModeFilter filter,
) {
  switch (filter) {
    case PeerConnectionModeFilter.all:
      return peers;
    case PeerConnectionModeFilter.id:
      return peers.where((p) => !isLanIpPeer(p)).toList();
    case PeerConnectionModeFilter.lanIp:
      return peers.where((p) => isLanIpPeer(p)).toList();
  }
}

/// Formats a local direct-IP endpoint (`IP:Port` or `[IPv6]:Port`).
/// Uses [kDefaultDirectAccessPort] (`21118`) when [port] is empty.
/// Idempotent when [ip] already includes a valid `:port`.
String formatDirectEndpoint(String ip, String port) {
  final cleanIp = ip.trim();
  if (cleanIp.isEmpty) return '';
  final requestedPort = port.trim();
  final effectivePort =
      requestedPort.isEmpty ? kDefaultDirectAccessPort : requestedPort;

  // Already bracketed IPv6 with or without port: `[addr]` or `[addr]:port`
  if (cleanIp.startsWith('[')) {
    final closeIdx = cleanIp.indexOf(']');
    if (closeIdx > 1) {
      final inner = cleanIp.substring(1, closeIdx);
      final rest = cleanIp.substring(closeIdx + 1);
      if (rest.isEmpty) {
        return '[$inner]:$effectivePort';
      }
      if (rest.startsWith(':')) {
        final existingPort = rest.substring(1);
        if (isValidPortString(existingPort)) {
          if (requestedPort.isEmpty || requestedPort == existingPort) {
            return '[$inner]:$existingPort';
          }
          return '[$inner]:$effectivePort';
        }
      }
    }
  }

  // Already formatted IPv4:port
  final firstColon = cleanIp.indexOf(':');
  final lastColon = cleanIp.lastIndexOf(':');
  if (firstColon > 0 && firstColon == lastColon) {
    final hostPart = cleanIp.substring(0, firstColon);
    final existingPort = cleanIp.substring(firstColon + 1);
    final parsed = InternetAddress.tryParse(hostPart);
    if (parsed != null &&
        parsed.type == InternetAddressType.IPv4 &&
        isValidPortString(existingPort)) {
      if (requestedPort.isEmpty || requestedPort == existingPort) {
        return '$hostPart:$existingPort';
      }
      return '$hostPart:$effectivePort';
    }
  }

  if (cleanIp.contains(':') && !cleanIp.startsWith('[')) {
    return '[$cleanIp]:$effectivePort';
  }
  return '$cleanIp:$effectivePort';
}

/// Picks the best LAN IPv4 address from a list of candidate addresses.
/// Prefers RFC1918 private LAN addresses (192.168.x.x, 10.x.x.x, 172.16-31.x.x)
/// over other non-loopback, non-link-local IPv4 addresses.
String selectPreferredLanIpv4(Iterable<String> candidates) {
  String? fallback;
  for (final raw in candidates) {
    final addr = raw.trim();
    if (addr.isEmpty) continue;
    final parsed = InternetAddress.tryParse(addr);
    if (parsed == null || parsed.type != InternetAddressType.IPv4) continue;
    if (parsed.isLoopback || parsed.isLinkLocal || parsed.isMulticast) continue;
    final octets = parsed.rawAddress;
    if (octets.length == 4) {
      final isPrivate = octets[0] == 192 && octets[1] == 168 ||
          octets[0] == 10 ||
          (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31);
      if (isPrivate) {
        return addr;
      }
      fallback ??= addr;
    }
  }
  return fallback ?? '';
}

/// Resolves the device's local LAN IP address, reading Rust's `local-ip-addr`
/// option first and falling back to Dart's `NetworkInterface.list()` (critical
/// when `ID Server` is unconfigured and no rendezvous socket has connected yet).
Future<String> resolveLocalLanIp({String? cachedOptionIp}) async {
  String optIp = cachedOptionIp?.trim() ?? '';
  if (optIp.isEmpty) {
    try {
      optIp = bind.mainGetOptionSync(key: 'local-ip-addr').trim();
    } catch (_) {
      optIp = '';
    }
  }
  if (optIp.isNotEmpty) {
    final parsed = InternetAddress.tryParse(optIp);
    if (parsed != null && !parsed.isLoopback && !parsed.isLinkLocal) {
      return optIp;
    }
  }
  if (isWeb) return optIp;
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
    final candidates = <String>[];
    for (final iface in interfaces) {
      final lowerName = iface.name.toLowerCase();
      if (lowerName.startsWith('utun') ||
          lowerName.startsWith('awdl') ||
          lowerName.startsWith('llw') ||
          lowerName.startsWith('docker') ||
          lowerName.startsWith('veth') ||
          lowerName.startsWith('br-')) {
        continue;
      }
      for (final addr in iface.addresses) {
        candidates.add(addr.address);
      }
    }
    final preferred = selectPreferredLanIpv4(candidates);
    if (preferred.isNotEmpty) return preferred;
    // Retry without interface-name filtering if every interface was filtered.
    final allCandidates = interfaces
        .expand((i) => i.addresses)
        .map((a) => a.address);
    return selectPreferredLanIpv4(allCandidates);
  } catch (_) {
    return optIp;
  }
}

/// Formats the session connection route (`P2P Direct` vs `Relay`, with transport
/// detail when informative) for display in `QualityMonitor` and toolbar tooltips.
String? formatSessionRoute({
  required bool? direct,
  required String streamType,
}) {
  if (direct == null) return null;
  var transport = streamType.trim();
  if (transport == 'Relay') {
    transport = 'TCP';
  }
  final base = direct ? 'P2P Direct' : 'Relay';
  if (transport.isEmpty) {
    return base;
  }
  return '$base ($transport)';
}
