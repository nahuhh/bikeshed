import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:built_in_tor/built_in_tor.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/amm.dart';
import '../models/bid.dart';
import '../models/bid_detail.dart';
import '../models/bid_filter.dart';
import '../models/fiat.dart';
import '../models/node_coin.dart';
import '../models/offer.dart';
import '../models/price_history.dart';
import '../models/smart_buy.dart';
import '../models/wallet.dart';
import '../models/wallet_tx.dart';
import '../services/api_service.dart';
import '../services/node_credentials.dart';
import '../services/node_snapshot.dart';
import '../services/node_stream.dart';
import '../services/socks_proxy.dart';
import '../services/watch_service.dart';
import '../services/watch_settings.dart';
import '../theme.dart';

enum LoadState { idle, loading, error }

class AppState extends ChangeNotifier {
  /// The platform credential store, never shared_preferences, which is plain text.
  static const _secureStore = FlutterSecureStorage();
  static const _passwordKey = NodeCredentials.passwordKey;

  ApiService? _api;

  String? _serverUrl;
  String? get serverUrl => _serverUrl;
  bool get isConfigured => _serverUrl != null && _serverUrl!.isNotEmpty;

  String? _savedUrl;
  String? get savedUrl => _savedUrl;

  SocksProxy? _proxy;
  SocksProxy? get proxy => _proxy;

  String? _unreachableReason;
  String? get unreachableReason => _unreachableReason;

  String? _launchFailure;
  String? takeLaunchFailure() {
    final failure = _launchFailure;
    _launchFailure = null;
    return failure;
  }

  String? _torStatus;
  String? get torStatus => _torStatus;

  void _setTorStatus(String status) {
    _torStatus = status;
    notifyListeners();
  }

  /// Never handed back to the UI: a prefilled field can be revealed on an unlocked device.
  String? _savedPassword;
  bool get hasSavedPassword => _savedPassword?.isNotEmpty ?? false;

  bool _autoLogin = false;
  bool get autoLogin => _autoLogin;

  bool _debugUi = false;
  bool get debugUi => _debugUi;

  bool _smartBuyChart = false;
  bool get smartBuyChart => _smartBuyChart;

  AppAccent _accent = AppAccent.blue;
  AppAccent get accent => _accent;

  static const minTextScale = 0.9;
  static const maxTextScale = 1.4;

  /// 100%: the widget sizes came out a step too small on a phone.
  static const baseTextScale = 1.05;
  double _textScale = 1;
  double get textScale => _textScale;

  FiatCurrency? _fiatCurrency;
  FiatCurrency? get fiatCurrency => _fiatCurrency;

  Map<String, double> _fiatRates = {};
  Map<String, DateTime> _fiatFetchedAt = {};

  bool _initializing = true;
  bool get initializing => _initializing;

  bool _walletLocked = false;
  bool get walletLocked => _walletLocked;

  bool _nodeRequiresAuth = true;
  bool get nodeRequiresAuth => _nodeRequiresAuth;

  WatchSettings _watch = WatchSettings.defaults;
  WatchSettings get watch => _watch;
  bool _watchUndecided = false;

  bool _watchRunning = false;
  bool get watchRunning => _watchRunning;

  List<Offer> offers = [];
  List<Offer> sentOffers = [];
  List<Bid> bids = [];
  List<Bid> sentBids = [];
  List<Wallet> wallets = [];

  final Map<NodeFeed, LoadState> _loadStates = {};
  final Map<NodeFeed, String> _loadErrors = {};
  final Set<NodeFeed> _loaded = {};

  LoadState get offersState => _loadStates[NodeFeed.offers] ?? LoadState.idle;
  LoadState get sentOffersState =>
      _loadStates[NodeFeed.sentOffers] ?? LoadState.idle;
  LoadState get bidsState => _loadStates[NodeFeed.bids] ?? LoadState.idle;
  LoadState get walletsState => _loadStates[NodeFeed.wallets] ?? LoadState.idle;
  LoadState get ammState => _loadStates[NodeFeed.amm] ?? LoadState.idle;

  String? get offersError => _loadErrors[NodeFeed.offers];
  String? get sentOffersError => _loadErrors[NodeFeed.sentOffers];
  String? get bidsError => _loadErrors[NodeFeed.bids];
  String? get walletsError => _loadErrors[NodeFeed.wallets];
  String? get ammError => _loadErrors[NodeFeed.amm];

  NodeStream? _stream;
  StreamSubscription<NodeFeed>? _streamSub;
  final Map<NodeFeed, Timer> _refreshes = {};
  bool _foreground = true;

  /// For screens reading `/json/wallets/<ticker>` rather than [wallets].
  final ValueNotifier<int> balanceRevision = ValueNotifier(0);

  final _offerEvents = StreamController<OfferEvent>.broadcast();
  Stream<OfferEvent> get offerEvents => _offerEvents.stream;

  final _streamConnected = StreamController<void>.broadcast();
  Stream<void> get streamConnected => _streamConnected.stream;

  bool? get liveUpdates => _liveUpdates;
  bool? _liveUpdates;

  /// Counted: a pull-to-refresh can overlap a live update.
  final Map<NodeFeed, int> _fetching = {};

  bool busy(Set<NodeFeed> feeds) => feeds.any(
      (feed) => _fetching.containsKey(feed) || _refreshes.containsKey(feed));

  void _beginFetch(NodeFeed feed) {
    _fetching.update(feed, (n) => n + 1, ifAbsent: () => 1);
    notifyListeners();
  }

  void _endFetch(NodeFeed feed) {
    final left = (_fetching[feed] ?? 1) - 1;
    if (left > 0) {
      _fetching[feed] = left;
    } else {
      _fetching.remove(feed);
    }
  }

  /// The node raises an event per offer seen and per swap step, so feeds wait out a burst.
  static const _refreshDelays = {
    NodeFeed.wallets: Duration(seconds: 5),
    NodeFeed.bids: Duration(seconds: 2),
    NodeFeed.offers: Duration(seconds: 8),
    NodeFeed.sentOffers: Duration(seconds: 3),
    NodeFeed.amm: Duration(seconds: 5),
  };

  /// Best effort: no keystore means no saved password, never a plain-text one.
  Future<bool> _writePassword(String value) async {
    try {
      await _secureStore.write(key: _passwordKey, value: value);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _deletePassword() async {
    try {
      await _secureStore.delete(key: _passwordKey);
    } catch (_) {
    }
  }

  /// Moves a plain-text password an older build left in shared_preferences.
  Future<String?> _loadStoredPassword(SharedPreferences prefs) async {
    final legacy = prefs.getString(_passwordKey);
    if (legacy != null) {
      await prefs.remove(_passwordKey);
      if (legacy.isNotEmpty) await _writePassword(legacy);
    }
    if (!_autoLogin) {
      await _deletePassword();
      return null;
    }
    try {
      return await _secureStore.read(key: _passwordKey);
    } catch (_) {
      return null;
    }
  }

  Future<void> initialize() async {
    WatchService.listenForExit();
    try {
      final prefs = await SharedPreferences.getInstance();
      _savedUrl = prefs.getString(NodeCredentials.urlKey);
      _proxy =
          SocksProxy.parse(prefs.getString(NodeCredentials.proxyKey) ?? '');
      _textScale = (await _rebasedTextScale(prefs) ?? 1)
          .clamp(minTextScale, maxTextScale);
      _autoLogin = prefs.getBool('auto_login') ?? false;
      _debugUi = prefs.getBool('debug_ui') ?? false;
      _smartBuyChart = prefs.getBool('smart_buy_chart') ?? false;
      _accent = AppAccent.values.asNameMap()[prefs.getString('accent')] ??
          AppAccent.blue;
      final storedFiat = FiatCurrency.fromTicker(
          prefs.getString('fiat_currency') ?? FiatCurrency.usd.ticker);
      _fiatCurrency =
          FiatCurrency.selectable.contains(storedFiat) ? storedFiat : null;
      _savedPassword = await _loadStoredPassword(prefs);
      _nodeRequiresAuth = prefs.getBool(NodeCredentials.requiresAuthKey) ?? true;
      _watchUndecided = await WatchSettings.undecided;
      _watch = await WatchSettings.load();
      _watchRunning = await WatchService.isRunning;
      if (_watch.enabled &&
          !_watchRunning &&
          (_savedUrl?.isNotEmpty ?? false)) {
        _watchRunning = await WatchService.resume(_watch);
      }

      if (_autoLogin && (_savedUrl?.isNotEmpty ?? false)) {
        final result = await configure(_savedUrl!,
            proxy: _proxy, useSavedPassword: true, autoLogin: true);
        // Only a rejection proves the password wrong.
        if (result == ConnResult.unauthorized) await forgetSavedPassword();
        if (result == ConnResult.unreachable) {
          _launchFailure = _unreachableReason ?? '';
        }
      }
    } catch (_) {
    } finally {
      _initializing = false;
      notifyListeners();
    }
  }

  Future<ConnResult> configure(
    String url, {
    SocksProxy? proxy,
    String? password,
    bool useSavedPassword = false,
    bool autoLogin = false,
    String? clientKey,
  }) async {
    if (useSavedPassword) password = _savedPassword;

    if (proxy == SocksProxy.builtInTor) {
      try {
        final host = Uri.tryParse(url)?.host ?? '';
        await BuiltInTor.ready(
          onBootstrap: (percent) => _setTorStatus('Starting Tor… $percent%'),
          onLookup: () =>
              _setTorStatus('Looking up the node\'s onion service…'),
          onion: host.endsWith('.onion') ? host : null,
          clientKey: clientKey,
        );
      } on SocketException catch (e) {
        _unreachableReason = e.message;
        return ConnResult.unreachable;
      } finally {
        _torStatus = null;
      }
    }

    // Identify the host before any credential leaves the device.
    final api = ApiService(baseUrl: url, proxy: proxy);
    final probe = await api.probe();
    _unreachableReason = api.unreachableReason;
    switch (probe) {
      case ProbeResult.unreachable:
        api.dispose();
        return ConnResult.unreachable;
      case ProbeResult.notBasicSwap:
        api.dispose();
        return ConnResult.notBasicSwap;
      case ProbeResult.open:
        password = null;
      case ProbeResult.authRequired:
        if (password == null || password.isEmpty) {
          api.dispose();
          return ConnResult.unauthorized;
        }
    }

    api.password = password;
    final result = await api.checkConnection();
    _unreachableReason = api.unreachableReason;
    if (result != ConnResult.ok && result != ConnResult.locked) {
      api.dispose();
      return result;
    }
    final sessionStart = _api == null;
    _api?.dispose();
    _api = api;
    api.onSnapshot = (snapshot, body) =>
        unawaited(NodeSnapshot.save(snapshot, body));
    _serverUrl = url;
    _savedUrl = url;
    _proxy = proxy;
    _autoLogin = autoLogin;
    _savedPassword = autoLogin ? password : null;
    _walletLocked = result == ConnResult.locked;

    final prefs = await SharedPreferences.getInstance();
    final nodeChanged = prefs.getString(NodeCredentials.urlKey) != url;
    final proxyChanged =
        prefs.getString(NodeCredentials.proxyKey) != proxy?.toString();
    await prefs.setString(NodeCredentials.urlKey, url);
    if (proxy == null) {
      await prefs.remove(NodeCredentials.proxyKey);
    } else {
      await prefs.setString(NodeCredentials.proxyKey, proxy.toString());
    }
    await prefs.setBool('auto_login', autoLogin);
    _nodeRequiresAuth = password != null;
    await prefs.setBool(NodeCredentials.requiresAuthKey, _nodeRequiresAuth);
    if (autoLogin && password != null && password.isNotEmpty) {
      if (!await _writePassword(password)) _savedPassword = null;
    } else {
      await _deletePassword();
    }
    if (nodeChanged) {
      await _forgetWatchHistory();
      await NodeSnapshot.clear();
    } else {
      if (proxyChanged) await _restartWatch();
      if (sessionStart) await _restoreSnapshot();
    }
    if (proxy != SocksProxy.builtInTor) await BuiltInTor.stop();
    _coins = const [];
    unawaited(ensureCoins());
    _startStream();
    notifyListeners();
    return result;
  }

  Future<void> _restoreSnapshot() async {
    final saved = await NodeSnapshot.load();
    T? read<T>(Snapshot snapshot, T Function(String body) parse) {
      final body = saved[snapshot];
      if (body == null) return null;
      try {
        return parse(body);
      } catch (_) {
        return null;
      }
    }

    T Function(String body) json<T>(T Function(dynamic data) parse) =>
        (body) => parse(jsonDecode(body));

    wallets = read(Snapshot.wallets, json(ApiService.walletsFrom)) ?? wallets;
    bids = read(Snapshot.bids, json(ApiService.bidsFrom)) ?? bids;
    sentBids = read(Snapshot.sentBids, json(ApiService.bidsFrom)) ?? sentBids;
    sentOffers =
        read(Snapshot.sentOffers, json(ApiService.offersFrom)) ?? sentOffers;
    ammStatus = read(Snapshot.ammState,
            json((data) => AmmStatus.fromJson(data as Map<String, dynamic>))) ??
        ammStatus;
    ammConfig = read(Snapshot.ammPage, AmmConfig.parseHtml) ?? ammConfig;
  }

  Future<void> _restartWatch() async {
    if (!await WatchService.isRunning) return;
    await WatchService.stop();
    _watchRunning = await WatchService.resume(_watch);
  }

  Future<void> _forgetWatchHistory() async {
    final running = await WatchService.isRunning;
    if (running) await WatchService.stop();
    await WatchService.forgetHistory();
    if (running) _watchRunning = await WatchService.resume(_watch);
  }

  Future<String?> unlockWallet(String password) => _attempt((api) async {
        await api.unlock(password);
        _walletLocked = false;
        notifyListeners();
      });

  void _noteError(Object e) {
    if (e is! ApiException || !e.isWalletLocked || _walletLocked) return;
    _walletLocked = true;
    notifyListeners();
  }

  Future<double?> _rebasedTextScale(SharedPreferences prefs) async {
    final saved = prefs.getDouble('text_scale');
    if (prefs.getBool('text_scale_rebased') ?? false) return saved;
    await prefs.setBool('text_scale_rebased', true);
    if (saved == null) return null;
    final rebased = ((saved / baseTextScale * 20).round() / 20)
        .clamp(minTextScale, maxTextScale);
    await prefs.setDouble('text_scale', rebased);
    return rebased;
  }

  Future<void> setTextScale(double scale) async {
    _textScale = scale.clamp(minTextScale, maxTextScale);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('text_scale', _textScale);
  }

  Future<void> setDebugUi(bool enabled) async {
    _debugUi = enabled;
    notifyListeners();
    await (await SharedPreferences.getInstance()).setBool('debug_ui', enabled);
  }

  Future<void> setSmartBuyChart(bool enabled) async {
    _smartBuyChart = enabled;
    notifyListeners();
    await (await SharedPreferences.getInstance())
        .setBool('smart_buy_chart', enabled);
  }

  Future<void> setAccent(AppAccent accent) async {
    _accent = accent;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('accent', accent.name);
  }

  Future<void> setFiatCurrency(FiatCurrency? currency) async {
    _fiatCurrency = currency;
    _clearFiatRates();
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    if (currency == null) {
      await prefs.setString('fiat_currency', 'off');
      return;
    }
    await prefs.setString('fiat_currency', currency.ticker);
    await loadFiatRates();
  }

  Future<void> setAutoLogin(bool enabled) async {
    _autoLogin = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('auto_login', enabled);

    final password = _api?.password;
    if (enabled && password != null && password.isNotEmpty) {
      _savedPassword = await _writePassword(password) ? password : null;
    } else {
      _savedPassword = null;
      await _deletePassword();
    }
    notifyListeners();
  }

  Future<void> watchByDefault() async {
    if (_watchUndecided) await setWatchEnabled(true);
  }

  Future<String?> setWatchEnabled(bool enabled) async {
    _watchUndecided = false;
    if (!enabled) {
      await WatchService.stop();
      _watch = _watch.copyWith(enabled: false);
      await _watch.save();
      _watchRunning = false;
      notifyListeners();
      return null;
    }

    var error = await WatchService.ensurePermission();
    final next = _watch.copyWith(enabled: true);
    if (error == null) {
      await next.save();
      error = await WatchService.start(next);
    }
    if (error != null) {
      await _watch.copyWith(enabled: false).save();
      _watchRunning = await WatchService.isRunning;
      notifyListeners();
      return error;
    }
    _watchRunning = true;
    final current = _watch.copyWith(enabled: true);
    if (current.transport != next.transport) return updateWatch(current);
    _watch = current;
    notifyListeners();
    return null;
  }

  Future<String?> updateWatch(WatchSettings settings) async {
    final reprobe = settings.wsPort != _watch.wsPort || _liveUpdates == false;
    _watch = settings;
    await _watch.save();
    if (reprobe) _startStream();
    notifyListeners();
    if (!_watchRunning) return null;
    final error = await WatchService.start(_watch);
    _watchRunning = await WatchService.isRunning;
    notifyListeners();
    return error;
  }

  Future<void> forgetSavedPassword() async {
    _savedPassword = null;
    _autoLogin = false;
    await _deletePassword();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('auto_login', false);
    notifyListeners();
  }

  void _endSession() {
    _stopStream();
    _loaded.clear();
    _api?.dispose();
    _api = null;
    _serverUrl = null;
    _walletLocked = false;
    offers = [];
    sentOffers = [];
    bids = [];
    sentBids = [];
    wallets = [];
    _clearFiatRates();
    ammConfig = null;
    ammStatus = null;
  }

  Future<void> logout() async {
    _endSession();
    await NodeSnapshot.clear();
    await setWatchEnabled(false);
    await BuiltInTor.stop();
    await WatchService.forgetHistory();
    await forgetSavedPassword();
  }

  Future<void> wipeData() async {
    _endSession();
    await NodeSnapshot.clear();
    await setWatchEnabled(false);
    await BuiltInTor.forgetClientKeys();
    _autoLogin = false;
    _savedUrl = null;
    _proxy = null;
    _savedPassword = null;
    await _deletePassword();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(NodeCredentials.urlKey);
    await prefs.remove(NodeCredentials.proxyKey);
    await prefs.remove('auto_login');
    await prefs.remove(NodeCredentials.requiresAuthKey);
    await WatchService.forgetHistory();
    notifyListeners();
  }

  Future<String?> lockWallets() => _attempt((api) async {
        await api.lock();
        _walletLocked = true;
        notifyListeners();
      });

  Future<Map<String, dynamic>> fetchNodeStatus() =>
      _call((api) => api.fetchNodeStatus());

  Future<T> _call<T>(Future<T> Function(ApiService api) request) async {
    final api = _api;
    if (api == null) throw ApiException('Not connected.');
    try {
      return await request(api);
    } catch (e) {
      _noteError(e);
      rethrow;
    }
  }

  Future<String?> _attempt(Future<void> Function(ApiService api) action) async {
    try {
      await _call(action);
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  Future<T?> _orNull<T>(Future<T?> Function(ApiService api) request) async {
    try {
      return await _call(request);
    } catch (_) {
      return null;
    }
  }

  /// The node opens the socket only when `wshost`/`wsport` are set.
  void _startStream() {
    _stopStream();
    if (_api == null || !_foreground) return;
    _liveUpdates = null;
    final stream = NodeStream(
      baseUrl: _serverUrl!,
      port: _watch.wsPort,
      proxy: _proxy,
      ownsOffer: _ownsOffer,
      onConnected: (connected) {
        if (_liveUpdates == connected) return;
        final probe = _liveUpdates == null;
        _liveUpdates = connected;
        if (connected) _streamConnected.add(null);
        if (probe) _followProbe(connected);
        notifyListeners();
      },
      onOffer: _offerEvents.add,
    );
    _stream = stream;
    _streamSub = stream.feeds.listen(_onNodeChange);
    unawaited(stream.start());
  }

  void _followProbe(bool reachable) {
    if (_watch.transportChosen) return;
    final transport =
        reachable ? WatchTransport.websocket : WatchTransport.poll;
    if (transport == _watch.transport) return;
    unawaited(updateWatch(_watch.copyWith(transport: transport)));
  }

  void _stopStream() {
    for (final timer in _refreshes.values) {
      timer.cancel();
    }
    _refreshes.clear();
    _walletSettle?.cancel();
    _walletSettle = null;
    _streamSub?.cancel();
    _streamSub = null;
    _stream?.close();
    _stream = null;
  }

  void setForeground(bool foreground) {
    if (_foreground == foreground) return;
    _foreground = foreground;
    if (!foreground) {
      _stopStream();
      return;
    }
    _startStream();
    unawaited(_recheckLock());
    _refreshLoaded();
    unawaited(loadFiatRates());
  }

  /// `/json/wallets` does not report a locked node; only `/json/networks` does.
  Future<void> _recheckLock() async {
    final api = _api;
    if (api == null) return;
    final result = await api.checkConnection();
    if (api != _api) return;
    if (result != ConnResult.ok && result != ConnResult.locked) return;
    final locked = result == ConnResult.locked;
    if (locked == _walletLocked) return;
    _walletLocked = locked;
    notifyListeners();
    if (!locked) _refreshLoaded();
  }

  void _onNodeChange(NodeFeed feed) {
    if (!_wants(feed)) return;
    final pending = _refreshes.remove(feed)?..cancel();
    _refreshes[feed] = Timer(_refreshDelays[feed]!, () {
      _refreshes.remove(feed);
      notifyListeners();
      unawaited(_refresh(feed));
    });
    if (pending == null) notifyListeners();
  }

  bool _ownsOffer(String offerId) =>
      sentOffers.any((o) => o.offerId == offerId) ||
      (ammStatus?.runtime.values.any((r) => r.offerIds.contains(offerId)) ??
          false);

  bool _wants(NodeFeed feed) => _loaded.contains(feed);

  Future<void> _refresh(NodeFeed feed) async {
    if (_api == null || _walletLocked) return;
    switch (feed) {
      case NodeFeed.wallets:
        balanceRevision.value++;
        await loadWallets(silent: true);
      case NodeFeed.bids:
        await loadBids(silent: true);
      case NodeFeed.offers:
        await loadOffers(silent: true);
      case NodeFeed.sentOffers:
        await loadSentOffers(silent: true);
      case NodeFeed.amm:
        await loadAmm(silent: true);
    }
  }

  void _refreshLoaded() {
    if (_api == null || _walletLocked) return;
    for (final feed in NodeFeed.values) {
      if (_wants(feed)) unawaited(_refresh(feed));
    }
  }

  /// [silent] keeps the load state and last error, for refreshes the user did not ask for.
  Future<void> _load(NodeFeed feed, bool silent,
      Future<void> Function(ApiService api) fetch) async {
    final api = _api;
    if (api == null) return;
    _loaded.add(feed);
    if (!silent) {
      _loadStates[feed] = LoadState.loading;
      _loadErrors.remove(feed);
    }
    _beginFetch(feed);
    try {
      await fetch(api);
      _loadStates[feed] = LoadState.idle;
      _loadErrors.remove(feed);
    } catch (e) {
      _noteError(e);
      if (!silent) {
        _loadErrors[feed] = e.toString();
        _loadStates[feed] = LoadState.error;
      }
    }
    _endFetch(feed);
    notifyListeners();
  }

  Future<void> loadOffers({bool silent = false}) => _load(
      NodeFeed.offers, silent, (api) async => offers = await api.fetchOffers());

  Future<void> loadSentOffers({bool silent = false}) =>
      _load(NodeFeed.sentOffers, silent,
          (api) async => sentOffers = await api.fetchSentOffers());

  Future<void> loadBids({bool silent = false}) =>
      _load(NodeFeed.bids, silent, (api) async {
        final results = await Future.wait([api.fetchBids(), api.fetchSentBids()]);
        bids = results[0];
        sentBids = results[1];
      });

  /// `/json/bids/<id>` returns a different shape from the list entry.
  Future<Bid?> findBid(String bidId) async {
    Bid? search() =>
        [...bids, ...sentBids].where((b) => b.bidId == bidId).firstOrNull;
    if (search() == null) await loadBids(silent: true);
    return search();
  }

  Future<Wallet?> findWallet(bool Function(Wallet) test) async {
    Wallet? search() => wallets.where(test).firstOrNull;
    if (search() == null) await loadWallets(silent: true);
    return search();
  }

  Future<Offer?> loadOffer(String offerId) =>
      _orNull((api) => api.fetchOffer(offerId));

  /// Concurrent `/json/walletbalances` calls can both time out.
  Future<void>? _walletsInFlight;

  StreamSubscription<List<Wallet>>? _walletSettle;

  Future<void> loadWallets({bool silent = false}) {
    return _walletsInFlight ??=
        _loadWallets(silent).whenComplete(() => _walletsInFlight = null);
  }

  DateTime? _lastFiatFetch;
  Future<void>? _fiatInFlight;
  Timer? _fiatExpiry;

  /// The node's own `saved_ttl` for a price.
  static const _fiatRateTtl = Duration(minutes: 5);

  static const _fiatRefreshLead = Duration(seconds: 30);

  void _clearFiatRates() {
    _fiatExpiry?.cancel();
    _fiatExpiry = null;
    _fiatRates = {};
    _fiatFetchedAt = {};
    _lastFiatFetch = null;
  }

  double? _fiatRate(String ticker) {
    final at = _fiatFetchedAt[ticker];
    if (at == null || DateTime.now().difference(at) >= _fiatRateTtl) {
      return null;
    }
    return _fiatRates[ticker];
  }

  void _scheduleFiatExpiry() {
    _fiatExpiry?.cancel();
    _fiatExpiry = null;
    if (_fiatFetchedAt.isEmpty) return;
    final oldest = _fiatFetchedAt.values.reduce((a, b) => a.isBefore(b) ? a : b);
    final expiresAt = oldest.add(_fiatRateTtl);
    final refreshAt = expiresAt.subtract(_fiatRefreshLead);
    final now = DateTime.now();
    if (_foreground && now.isBefore(refreshAt)) {
      _fiatExpiry = Timer(refreshAt.difference(now), () {
        _fiatExpiry = null;
        unawaited(
            loadFiatRates(force: true).whenComplete(_scheduleFiatExpiry));
      });
      return;
    }
    final wait = expiresAt.difference(now);
    _fiatExpiry = Timer(wait.isNegative ? Duration.zero : wait, _dropExpiredFiat);
  }

  void _dropExpiredFiat() {
    _fiatExpiry = null;
    final live = {
      for (final entry in _fiatFetchedAt.entries)
        if (_fiatRate(entry.key) != null) entry.key: entry.value,
    };
    _fiatRates = {
      for (final ticker in live.keys) ticker: _fiatRates[ticker]!,
    };
    _fiatFetchedAt = live;
    notifyListeners();
    _scheduleFiatExpiry();
  }

  Future<void> loadFiatRates({bool force = false}) {
    final currency = _fiatCurrency;
    if (currency == null || _api == null || wallets.isEmpty) {
      return Future.value();
    }
    final last = _lastFiatFetch;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 60)) {
      return Future.value();
    }
    return _fiatInFlight ??=
        _loadFiatRates(currency).whenComplete(() => _fiatInFlight = null);
  }

  Future<void> _loadFiatRates(FiatCurrency currency) async {
    final tickers = wallets.map((w) => w.ticker).toSet().toList();
    try {
      final rates =
          await _api!.fetchCoinPrices(tickers, currency: currency.ticker);
      if (currency != _fiatCurrency || rates.isEmpty) return;
      _lastFiatFetch = DateTime.now();
      _mergeFiatRates(rates);
    } catch (_) {
      // Unawaited, so anything escaping would be an unhandled async error.
    }
  }

  // The node omits coins without a fresh price, so merge rather than replace.
  void _mergeFiatRates(Map<String, double> rates) {
    final now = DateTime.now();
    _fiatRates = {..._fiatRates, ...rates};
    _fiatFetchedAt = {
      ..._fiatFetchedAt,
      for (final ticker in rates.keys) ticker: now,
    };
    _scheduleFiatExpiry();
    notifyListeners();
  }

  /// A price under a minute old, for turning a typed fiat amount into coins.
  /// The node only polls its source when the stored price is older.
  Future<FiatConversion?> tradingConversion(String ticker) async {
    final currency = _fiatCurrency;
    if (currency == null) return null;
    Future<double?> read({required bool refresh}) async {
      final rates = await _orNull((api) => api.fetchCoinPrices([ticker],
          currency: currency.ticker, ttl: 60, refresh: refresh));
      if (rates == null || rates.isEmpty || currency != _fiatCurrency) {
        return null;
      }
      _mergeFiatRates(rates);
      return rates[ticker];
    }

    final rate = await read(refresh: false) ?? await read(refresh: true);
    return rate == null ? null : FiatConversion(currency, rate);
  }

  double? fiatValue(String ticker, double amount) {
    if (_fiatCurrency == null) return null;
    final rate = _fiatRate(ticker);
    return rate == null ? null : rate * amount;
  }

  double? get fiatTotal {
    if (_fiatCurrency == null) return null;
    double? total;
    for (final wallet in wallets) {
      final rate = _fiatRate(wallet.ticker);
      if (rate == null) continue;
      total = (total ?? 0) + rate * (double.tryParse(wallet.balance) ?? 0);
    }
    return total;
  }

  Future<void> _loadWallets(bool silent) {
    unawaited(loadFiatRates());
    return _load(NodeFeed.wallets, silent, (api) async {
      _walletSettle?.cancel();
      wallets = await api.fetchWallets();
      _followWallets(api);
      unawaited(loadFiatRates());
    });
  }

  void _followWallets(ApiService api) {
    if (!_foreground) return;
    _walletSettle = api.settlingWallets(wallets).listen(
      (next) {
        wallets = next;
        notifyListeners();
      },
      onError: _noteError,
      cancelOnError: true,
    );
  }

  Future<String> placeBid(
    String offerId, {
    required String amountFrom,
    String? amountTo,
  }) =>
      _call((api) => api.placeBid(
            offerId: offerId,
            amountFrom: amountFrom,
            amountTo: amountTo,
          ));

  /// Sends the full coin_to balance, the fee covered by a prefunded tx.
  Future<String> placeBidFullBalance(
    String offerId, {
    required String amountTo,
    required String bidRate,
  }) =>
      _call((api) async {
        final pre = await api.getSubfeeBidTx(
          offerId: offerId,
          amountTo: amountTo,
          bidRate: bidRate,
        );
        return api.placeBid(
          offerId: offerId,
          amountFrom: pre['amount_from'].toString(),
          bidRate: bidRate,
          prefundedBidTx: pre['bid_tx'].toString(),
        );
      });

  AmmConfig? ammConfig;
  AmmStatus? ammStatus;

  List<AmmOfferTemplate> get ammOffers => ammConfig?.offers ?? const [];

  AmmRuntime ammRuntimeFor(String templateId) =>
      ammStatus?.runtime[templateId] ?? const AmmRuntime();

  Future<void> loadAmm({bool silent = false}) =>
      _load(NodeFeed.amm, silent, (api) async {
        final results =
            await Future.wait([api.fetchAmmConfig(), api.fetchAmmStatus()]);
        ammConfig = results[0] as AmmConfig;
        ammStatus = results[1] as AmmStatus;
      });

  Future<String?> setAmmRunning(bool running) => _attempt((api) async {
        running ? await api.startAmm() : await api.stopAmm();
        await loadAmm();
      });

  Future<String?> setAmmAutostart(bool enabled) async {
    if (_api == null) return 'Not connected.';
    final previous = ammConfig;
    if (previous != null) {
      ammConfig = AmmConfig(raw: previous.raw, autostart: enabled);
      notifyListeners();
    }
    final error = await _attempt((api) => api.setAmmAutostart(enabled));
    if (error != null) {
      ammConfig = previous;
      notifyListeners();
    }
    return error;
  }

  List<NodeCoin> _coins = const [];

  Future<void> ensureCoins() async {
    if (_coins.isNotEmpty) return;
    final coins = await _orNull((api) => api.fetchCoins());
    if (coins == null) return;
    _coins = coins;
    notifyListeners();
  }

  double? coinMinimum(int id) =>
      _coins.where((c) => c.id == id).firstOrNull?.minAmount;

  double? coinMinimumNamed(String name) =>
      _coins.where((c) => c.name == name).firstOrNull?.minAmount;

  Future<double?> lookupMarketRate(int coinFrom, int coinTo) =>
      _orNull((api) => api.fetchMarketRate(coinFrom, coinTo));

  Future<List<PricePoint>> loadPairHistory(int coinFrom, int coinTo,
      {required int days}) async {
    final series = await _orNull(
        (api) => api.fetchPriceHistory([coinFrom, coinTo], days: days));
    if (series == null) return const [];
    return pairRates(series[coinFrom] ?? const [], series[coinTo] ?? const []);
  }

  Future<String?> saveAmmOffer(Map<String, dynamic> offer) {
    final template = AmmOfferTemplate(offer);
    return _saveAmmOffers((templates) {
      final offers = templates.map((t) => t.raw).toList();
      final index = offers.indexWhere((o) => o['id'] == offer['id']);
      if (index < 0) {
        offers.add(offer);
      } else {
        offers[index] = offer;
      }
      return offers;
    }, revokeTemplate: template.enabled ? null : template.id);
  }

  Future<String?> deleteAmmOffer(String id) => _saveAmmOffers(
      (templates) =>
          [for (final t in templates) if (t.id != id) t.raw],
      revokeTemplate: id);

  /// No endpoint for this: the web UI also resets a budget with a new template id.
  Future<String?> resetAmmOffer(String id) {
    final freshId = 'offer_${DateTime.now().millisecondsSinceEpoch}';
    return _saveAmmOffers((templates) => [
          for (final t in templates)
            t.id == id ? {...t.raw, 'id': freshId} : t.raw
        ]);
  }

  Future<String?> setAmmOfferEnabled(String id, bool enabled) =>
      _saveAmmOffers(
          (templates) => [
                for (final t in templates)
                  t.id == id ? {...t.raw, 'enabled': enabled} : t.raw
              ],
          revokeTemplate: enabled ? null : id);

  /// A disabled template's offers stay live, so revoke them as the web UI does.
  Future<String?> _saveAmmOffers(
    List<Map<String, dynamic>> Function(List<AmmOfferTemplate> templates) edit, {
    String? revokeTemplate,
  }) async {
    final config = ammConfig;
    if (config == null) return 'AMM config not loaded.';
    final offers = edit(config.offers);
    final api = _api;
    if (api == null) return 'Not connected.';
    try {
      await api.saveAmmConfig(config.withOffers(offers));
    } catch (e) {
      _noteError(e);
      return e.toString();
    }
    final revokeError = revokeTemplate == null
        ? null
        : await _revokeAmmOffers(api, revokeTemplate);
    await loadAmm();
    return revokeError;
  }

  Future<String?> _revokeAmmOffers(ApiService api, String templateId) async {
    var offerIds = const <String>[];
    try {
      final status = await api.fetchAmmStatus();
      offerIds = status.runtime[templateId]?.offerIds ?? const [];
    } catch (e) {
      _noteError(e);
      return 'Saved, but its live offers could not be listed to revoke: $e';
    }

    var failed = 0;
    String? reason;
    for (final offerId in offerIds) {
      try {
        await api.revokeOffer(offerId);
      } catch (e) {
        if (_offerAlreadyGone(e)) continue;
        _noteError(e);
        failed++;
        reason ??= e.toString();
      }
    }
    if (failed == 0) return null;
    return 'Saved, but $failed of ${offerIds.length} live offers could not be '
        'revoked: $reason';
  }

  static bool _offerAlreadyGone(Object e) {
    final message = e.toString();
    return message.contains('Offer has expired') ||
        message.contains('Offer not active') ||
        message.contains('Offer not found');
  }

  /// Exactly one of [receiveAmount], [spendAmount] or [spendMax] should be set.
  Future<BuyPlan> planSmartBuy({
    required int coinFrom,
    required int coinTo,
    String? receiveAmount,
    String? spendAmount,
    bool spendMax = false,
    RateAnchor anchor = RateAnchor.market,
    double slipPercent = 5.0,
    int maxBids = 15,
    List<String> manualOffers = const [],
  }) =>
      _call((api) => api.planMultiBid(
            coinFrom: coinFrom,
            coinTo: coinTo,
            receiveAmount: receiveAmount,
            spendAmount: spendAmount,
            spendMax: spendMax,
            anchor: anchor,
            slipPercent: slipPercent,
            maxBids: maxBids,
            manualOffers: manualOffers,
          ));

  final ValueNotifier<BidFilter> bidFilter = ValueNotifier(const BidFilter());

  final ValueNotifier<PlanShortfall?> smartBuyRetry = ValueNotifier(null);

  void requestSmartBuyRetry(PlanShortfall shortfall) {
    smartBuyRetry.value = shortfall;
  }

  /// Hides the retry until its legs reach the bid list, so it cannot go out twice.
  final Map<String, int> _retriesInFlight = {};

  void noteRetryPlaced(String planId, int legCount) {
    _retriesInFlight[planId] = legCount;
  }

  bool retryInFlight(String planId, int legCount) {
    final placedAt = _retriesInFlight[planId];
    if (placedAt == null) return false;
    if (legCount > placedAt) {
      _retriesInFlight.remove(planId);
      return false;
    }
    return true;
  }

  Future<BulkBidResult> placeSmartBuy(
    BuyPlan plan, {
    String? planId,
    int? legTimeoutMinutes,
  }) =>
      _call((api) async {
        final result = await api.placeMultiBid(
          legs: plan.legs,
          planId: planId,
          legTimeoutMinutes: legTimeoutMinutes,
        );
        if (result.placedCount > 0) {
          await loadBids();
          await loadWallets();
        }
        return result;
      });

  Future<WalletDetail> loadWalletDetail(String ticker) =>
      _call((api) => api.fetchWalletDetail(ticker));

  Future<WalletTxPage> loadWalletTransactions(
    String ticker, {
    int page = 1,
    String filter = 'all',
  }) =>
      _call((api) =>
          api.fetchWalletTransactions(ticker, page: page, filter: filter));

  Future<String> newDepositAddress(String ticker) =>
      _call((api) => api.newDepositAddress(ticker));

  Future<void> setEvmAccount(String ticker, int account) async {
    await _call((api) => api.setEvmAccount(ticker, account));
    await loadWallets(silent: true);
  }

  Future<String> newSmsgAddress(String note) =>
      _call((api) => api.newSmsgAddress(note));

  Future<void> rotateMwebAddress(String ticker) =>
      _call((api) => api.rotateMwebAddress(ticker));

  Future<String> loadMwebChange(String ticker) =>
      _call((api) => api.fetchMwebChange(ticker));

  Future<String> convertMwebChange(String ticker) =>
      _call((api) => api.convertMwebChange(ticker));

  Future<String> withdraw({
    required String ticker,
    required String address,
    String? value,
    bool subfee = false,
    bool sweepall = false,
    bool xmrLike = false,
    String? typeFrom,
    String? typeTo,
  }) =>
      _call((api) async {
        final txid = await api.withdraw(
          ticker: ticker,
          address: address,
          value: value,
          subfee: subfee,
          sweepall: sweepall,
          xmrLike: xmrLike,
          typeFrom: typeFrom,
          typeTo: typeTo,
        );
        await loadWallets();
        return txid;
      });

  Wallet? walletForCoin(String coinName) {
    final c = coinName.toLowerCase();
    return wallets
        .where((w) => w.name.toLowerCase() == c || w.ticker.toLowerCase() == c)
        .firstOrNull;
  }

  String symbolFor(String coinName) {
    final symbol = walletForCoin(coinName)?.symbol ?? '';
    return symbol.isEmpty ? coinName : symbol;
  }

  Future<bool> revokeOffer(String offerId) async =>
      await _attempt((api) async {
        await api.revokeOffer(offerId);
        await loadSentOffers();
      }) ==
      null;

  Future<BidDetail> fetchBid(String bidId) =>
      _call((api) => api.fetchBid(bidId));

  Future<List<BidTimelineEntry>> fetchBidTimeline(String bidId) =>
      _call((api) => api.fetchBidTimeline(bidId));

  Future<bool> acceptBid(String bidId) async =>
      await _attempt((api) async {
        await api.acceptBid(bidId);
        await loadBids();
      }) ==
      null;

  Future<bool> abandonBid(String bidId) async =>
      await _attempt((api) async {
        await api.abandonBid(bidId);
        await loadBids();
      }) ==
      null;

  @override
  void dispose() {
    _stopStream();
    balanceRevision.dispose();
    _offerEvents.close();
    _streamConnected.close();
    _api?.dispose();
    super.dispose();
  }
}
