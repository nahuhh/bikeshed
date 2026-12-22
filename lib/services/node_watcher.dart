import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/node_event.dart';
import '../util/stamp.dart';
import 'api_service.dart';
import 'node_credentials.dart';
import 'node_stream.dart';
import 'notifications.dart';
import 'socks_proxy.dart';
import 'watch_settings.dart';

@pragma('vm:entry-point')
void startNodeWatcher() {
  FlutterForegroundTask.setTaskHandler(NodeWatcher());
}

/// Runs in the service isolate; it reaches the app only through storage.
class NodeWatcher extends TaskHandler {
  static const seenKey = 'watch_seen';
  static const balancesKey = 'watch_balances';
  static const updateKey = 'watch_update_version';

  static const exitAction = 'exit';

  /// walletbalances makes the node query every coin daemon.
  static const _balanceInterval = Duration(seconds: 45);

  /// Backstop for balance moves a live socket stays quiet about.
  static const _balanceSweep = Duration(minutes: 12);

  /// The node re-reads GitHub at most every four hours.
  static const _updateInterval = Duration(hours: 1);

  static const _seenCap = 100;

  static const _unreachableGrace = Duration(minutes: 5);

  static const _unreachableRetry = Duration(minutes: 5);

  ApiService? _api;
  SocksProxy? _proxy;

  String? _url;

  WatchSettings _settings = WatchSettings.defaults;
  Map<int, String> _coinNames = const {};
  final Set<String> _seen = <String>{};

  /// By id: the node reports all Particl variants as PART.
  Map<int, double> _balances = {};

  String? _announcedVersion;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _socketSub;
  bool _connecting = false;
  bool _polling = false;
  bool _checkingBalances = false;
  bool _exiting = false;

  final _pollGate = _RetryGate();
  final _socketGate = _RetryGate();
  DateTime? _lastBalanceCheck;
  DateTime? _lastUpdateCheck;
  String _status = 'Starting…';

  String _socketStatus = 'Starting…';

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    await AppNotifications.init();
    _settings = await WatchSettings.load(reload: true);

    final prefs = await SharedPreferences.getInstance();
    _seen
      ..clear()
      ..addAll(prefs.getStringList(seenKey) ?? const []);
    _balances = _decodeBalances(prefs.getString(balancesKey));
    _announcedVersion = prefs.getString(updateKey);

    final creds = await NodeCredentials.load();
    if (creds.url == null || creds.url!.isEmpty) {
      _setStatus('No node configured');
      return;
    }
    if (creds.requiresAuth && (creds.password?.isEmpty ?? true)) {
      _setStatus('Needs the saved node password');
      return;
    }

    _url = creds.url!;
    _proxy = creds.proxy;
    _api = ApiService(
        baseUrl: _url!, password: creds.password, proxy: _proxy);
    await _loadCoinNames();

    await _checkBalances(after: Duration.zero);

    if (_settings.transport == WatchTransport.websocket) {
      await _connectSocket(_url!);
    } else {
      unawaited(_poll());
    }
  }

  Future<void> _loadCoinNames() async {
    if (_coinNames.isNotEmpty) return;
    try {
      _coinNames = {
        for (final coin in await _api!.fetchCoins())
          if (coin.name.isNotEmpty) coin.id: coin.name,
      };
    } catch (_) {}
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    if (_api == null) return;
    if (_socket != null) {
      unawaited(_sweep());
      return;
    }
    if (_settings.transport == WatchTransport.websocket && _socketGate.due) {
      // Doubles as the reconnect timer.
      unawaited(_connectSocket(_url!));
      return;
    }
    unawaited(_poll());
  }

  Future<void> _sweep() async {
    await _checkBalances(after: _balanceSweep);
    await _checkUpdate();
  }

  @override
  void onNotificationButtonPressed(String id) {
    if (id != exitAction) return;
    _exiting = true;
    // Killing the process under a live Activity leaves the task in Recents.
    FlutterForegroundTask.sendDataToMain(exitAction);
    unawaited(FlutterForegroundTask.stopService());
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    await _socketSub?.cancel();
    await _socket?.close();
    _socket = null;
    _api?.dispose();
    _api = null;
    // Exiting before onDestroy has Android restart the service.
    if (_exiting) exit(0);
  }

  Future<void> _poll() async {
    if (_polling) return;
    if (!_pollGate.due) return;
    _polling = true;
    _pollGate.noteTry();
    try {
      final events = await _api!.fetchNotifications();
      await _loadCoinNames();
      await _announce(events, allowPrime: true);
      final prompted =
          _settings.transport == WatchTransport.websocket && _socket != null;
      await _checkBalances(after: prompted ? _balanceSweep : _balanceInterval);
      await _checkUpdate();
      _pollGate.noteReached();
      _setStatus(_settings.transport == WatchTransport.poll
          ? 'Checked ${formatClock(DateTime.now())}'
          : _socketStatus);
    } on ApiException catch (e) {
      _pollGate.noteReached();
      _setStatus(e.isWalletLocked ? 'Node wallets locked' : e.message);
    } catch (_) {
      _pollGate.noteUnreachable();
      _setStatus(_heldStatus('Node unreachable', _pollGate));
    } finally {
      _polling = false;
    }
  }

  static String _heldStatus(String what, _RetryGate gate) {
    final next = gate.nextTry;
    return next == null ? what : '$what, next try ${formatClock(next)}';
  }

  /// The node checks Origin against its html port. dart:io sends none, which
  /// it allows; a proxy that adds one is refused like an unreachable port.
  Future<void> _connectSocket(String baseUrl) async {
    if (_connecting || _socket != null) return;
    _connecting = true;
    _socketGate.noteTry();
    try {
      final socket =
          await connectNodeSocket(baseUrl, _settings.wsPort, _proxy);
      _socket = socket;
      _socketSub = socket.listen(
        _onFrame,
        onDone: _dropSocket,
        onError: (_) => _dropSocket(),
        cancelOnError: true,
      );
      _socketGate.noteReached();
      _setSocketStatus('Connected');
    } catch (_) {
      _socketGate.noteUnreachable();
      _setSocketStatus(_heldStatus(
          'Socket unreachable on port ${_settings.wsPort}', _socketGate));
    } finally {
      _connecting = false;
    }
    unawaited(_poll());
  }

  void _dropSocket() {
    _socketSub?.cancel();
    _socketSub = null;
    _socket = null;
    _setSocketStatus('Reconnecting…');
  }

  void _onFrame(dynamic frame) {
    final decoded = decodeNodeFrame(frame);
    if (decoded == null) return;
    final name = (decoded['event'] ?? '').toString();
    if (name == 'coin_balance_updated') {
      unawaited(_checkBalances(after: _balanceInterval));
      return;
    }
    final type = NodeEventType.fromWsName(name);
    if (type == null) return;
    unawaited(_announce([
      NodeEvent(type: type, data: Map<String, dynamic>.from(decoded))
    ], allowPrime: false));
  }

  /// [allowPrime] is false for the socket, whose frames are all live.
  Future<void> _announce(
    List<NodeEvent> events, {
    required bool allowPrime,
  }) async {
    final prime = allowPrime && _seen.isEmpty;
    var added = false;

    for (final event in events) {
      if (!_seen.add(event.key)) continue;
      added = true;
      if (prime || !_settings.categories.contains(event.type.category)) {
        continue;
      }
      if (event.type == NodeEventType.updateAvailable &&
          !await _rememberUpdate(event.data['latest_version'])) {
        continue;
      }
      await AppNotifications.show(
        key: event.key,
        title: event.type.label,
        body: event.describe(_coinNames),
        channel: event.type.channel,
        target: event.notificationTarget,
      );
    }
    if (!added) return;

    while (_seen.length > _seenCap) {
      _seen.remove(_seen.first);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(seenKey, _seen.toList());
  }

  /// The node raises UPDATE_AVAILABLE once per run, so a later release is
  /// only seen through /json/updatestatus.
  Future<void> _checkUpdate() async {
    final last = _lastUpdateCheck;
    if (last != null && DateTime.now().difference(last) < _updateInterval) {
      return;
    }
    _lastUpdateCheck = DateTime.now();
    try {
      final status = await _api!.fetchNodeStatus();
      if (status['update_available'] != true) return;
      final version = (status['latest_version'] ?? '').toString();
      if (version.isEmpty) return;
      await _announce([
        NodeEvent(
          type: NodeEventType.updateAvailable,
          data: {
            'latest_version': version,
            'current_version': status['current_version'],
          },
        )
      ], allowPrime: false);
    } catch (_) {
    }
  }

  Future<bool> _rememberUpdate(Object? version) async {
    final text = (version ?? '').toString();
    if (text.isEmpty || text == _announcedVersion) return false;
    _announcedVersion = text;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(updateKey, text);
    return true;
  }

  Future<void> _checkBalances({required Duration after}) async {
    if (!_settings.categories.contains(WatchCategory.wallet)) return;
    if (_checkingBalances) return;
    final last = _lastBalanceCheck;
    if (last != null && DateTime.now().difference(last) < after) return;
    _checkingBalances = true;
    _lastBalanceCheck = DateTime.now();
    try {
      final first = await _api!.fetchWallets();
      final wallets = await _api!
          .settlingWallets(first)
          .fold(first, (_, latest) => latest);
      final prime = _balances.isEmpty;
      final next = Map<int, double>.from(_balances);
      final alerts = <BalanceAlert>[];

      for (final wallet in wallets) {
        if (!wallet.haveData) continue;
        final total = wallet.total;
        final previous = next[wallet.id];
        next[wallet.id] = total;
        if (prime || previous == null || previous == total) continue;
        alerts.add(BalanceAlert(
          ticker: wallet.ticker,
          symbol: wallet.symbol,
          delta: total - previous,
          total: total,
        ));
      }

      if (mapEquals(next, _balances)) return;
      _balances = next;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(balancesKey, _encodeBalances(next));

      for (final alert in alerts) {
        await AppNotifications.show(
          key: alert.key,
          title: alert.title,
          body: alert.body,
          channel: alert.incoming
              ? EventChannel.coinsReceived
              : EventChannel.coinsSent,
          target: alert.ticker,
        );
      }
    } catch (_) {
    } finally {
      _checkingBalances = false;
    }
  }

  static Map<int, double> _decodeBalances(String? stored) {
    if (stored == null || stored.isEmpty) return {};
    try {
      final decoded = jsonDecode(stored);
      if (decoded is! Map) return {};
      return decoded.map((k, v) => MapEntry(
          int.tryParse(k.toString()) ?? -1,
          (v is num) ? v.toDouble() : double.tryParse(v.toString()) ?? 0))
        ..removeWhere((k, _) => k < 0);
    } catch (_) {
      return {};
    }
  }

  static String _encodeBalances(Map<int, double> balances) =>
      jsonEncode(balances.map((k, v) => MapEntry(k.toString(), v)));

  void _setSocketStatus(String status) {
    _socketStatus = status;
    _setStatus(status);
  }

  void _setStatus(String status) {
    if (status == _status) return;
    _status = status;
    FlutterForegroundTask.updateService(notificationText: status);
  }
}

class _RetryGate {
  DateTime? _failingSince;
  DateTime? _lastTry;

  DateTime? get nextTry {
    final since = _failingSince;
    final last = _lastTry;
    if (since == null || last == null) return null;
    if (last.difference(since) < NodeWatcher._unreachableGrace) return null;
    return last.add(NodeWatcher._unreachableRetry);
  }

  bool get due {
    final next = nextTry;
    return next == null || !DateTime.now().isBefore(next);
  }

  void noteTry() => _lastTry = DateTime.now();

  void noteReached() => _failingSince = null;

  void noteUnreachable() => _failingSince ??= DateTime.now();
}
