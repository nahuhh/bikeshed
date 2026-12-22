import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient, SocketException;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import '../models/amm.dart';
import '../models/bid.dart';
import '../models/bid_detail.dart';
import '../models/node_coin.dart';
import '../models/node_event.dart';
import '../models/offer.dart';
import '../models/price_history.dart';
import '../models/smart_buy.dart';
import '../models/wallet.dart';
import '../models/wallet_tx.dart';
import 'node_snapshot.dart';
import 'socks_proxy.dart';

class ApiException implements Exception {
  final String message;
  final int? statusCode;

  /// The node's own `"locked": true`, which only some of its routes send.
  final bool locked;

  ApiException(this.message, {this.statusCode, this.locked = false});

  /// Every wording of the node's lock error has "must be unlocked"; a bare
  /// "Wallet locked:" can be a lite wallet that failed to start.
  bool get isWalletLocked =>
      locked || message.toLowerCase().contains('must be unlocked');

  @override
  String toString() => message;
}

enum ConnResult {
  ok,
  locked,
  unauthorized,
  unreachable,
  notBasicSwap,
}

enum ProbeResult { open, authRequired, notBasicSwap, unreachable }

class ApiService {
  static const _timeout = Duration(seconds: 60);

  /// Unlocking decrypts every wallet on the node, slow for XMR-like ones.
  static const _unlockTimeout = Duration(seconds: 180);

  /// Bulk bids and XMR sweeps answer late, and the node carries on past a
  /// client timeout, so a short one reports a working send as failed.
  static const _sendTimeout = Duration(seconds: 180);

  String baseUrl;
  String? password;
  String? _sessionCookie;
  final http.Client _client;

  String? unreachableReason;

  void Function(Snapshot snapshot, String body)? onSnapshot;

  ApiService({required this.baseUrl, this.password, SocksProxy? proxy})
      : _client = IOClient(proxy?.httpClient() ?? HttpClient());

  String get _normalizedBase {
    var url = baseUrl.trim();
    if (!url.startsWith('http')) url = 'http://$url';
    if (url.endsWith('/')) url = url.substring(0, url.length - 1);
    return url;
  }

  Map<String, String> get _headers {
    final headers = <String, String>{'Content-Type': 'application/json'};
    if (_sessionCookie != null) {
      headers['Cookie'] = _sessionCookie!;
    } else if (password != null && password!.isNotEmpty) {
      final encoded = base64Encode(utf8.encode(':$password'));
      headers['Authorization'] = 'Basic $encoded';
    }
    return headers;
  }

  Future<void> login() async {
    if (password == null || password!.isEmpty) return;
    final url = Uri.parse('$_normalizedBase/json/login');
    final resp = await _client.post(
      url,
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'password': password}),
    ).timeout(_timeout);
    if (resp.statusCode == 200) {
      final cookie = resp.headers['set-cookie'];
      if (cookie != null) {
        _sessionCookie = cookie.split(';').first;
      }
    } else {
      throw ApiException('Login failed', statusCode: resp.statusCode);
    }
  }

  /// Outside `/json` a lapsed session redirects to `/login`; following it
  /// returns the login form to a GET and fakes success for a POST.
  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, String> headers = const {},
    String? body,
    Map<String, String>? fields,
    Duration? timeout,
  }) async {
    final url = Uri.parse('$_normalizedBase$path');
    Future<http.Response> attempt() {
      final request = http.Request(method, url)
        ..followRedirects = false
        ..headers.addAll({..._headers, ...headers});
      if (body != null) request.body = body;
      if (fields != null) request.bodyFields = fields;
      return _client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout ?? _timeout);
    }

    final resp = await attempt();
    if (resp.statusCode != 401 && !_redirectsToLogin(resp)) return resp;
    _sessionCookie = null;
    await login();
    final retry = await attempt();
    if (_redirectsToLogin(retry)) {
      throw ApiException('The node asked to sign in again.', statusCode: 401);
    }
    return retry;
  }

  static bool _redirectsToLogin(http.Response resp) =>
      resp.statusCode >= 300 &&
      resp.statusCode < 400 &&
      Uri.tryParse(resp.headers['location'] ?? '')?.path == '/login';

  Future<dynamic> _get(String path) async =>
      _kept(path, await _send('GET', path), _parseResponse);

  Future<String> _getText(String path) async =>
      _kept(path, await _send('GET', path), _text);

  Future<dynamic> _post(
    String path,
    Map<String, dynamic> body, {
    Duration? timeout,
  }) async =>
      _kept(
        path,
        await _send('POST', path, body: jsonEncode(body), timeout: timeout),
        _parseResponse,
      );

  T _kept<T>(String path, http.Response resp, T Function(http.Response) read) {
    final data = read(resp);
    final snapshot = Snapshot.forPath(path);
    if (snapshot != null) onSnapshot?.call(snapshot, utf8.decode(resp.bodyBytes));
    return data;
  }

  static http.Response _ok(http.Response resp) {
    if (resp.statusCode >= 400) {
      throw ApiException('HTTP ${resp.statusCode}', statusCode: resp.statusCode);
    }
    return resp;
  }

  /// The node sends `Content-Type: json`, which `resp.body` throws on.
  static String _text(http.Response resp) => utf8.decode(_ok(resp).bodyBytes);

  dynamic _parseResponse(http.Response resp) {
    final decoded = jsonDecode(_text(resp));
    if (decoded is Map && decoded.containsKey('error')) {
      throw ApiException(
        decoded['error'].toString(),
        locked: decoded['locked'] == true,
      );
    }
    return decoded;
  }

  /// Probes without credentials first: Basic auth would hand the password to
  /// whatever answers at a mistyped or hostile address.
  Future<ProbeResult> probe() async {
    final url = Uri.parse('$_normalizedBase/json/networks');
    final http.Response resp;
    try {
      resp = await _client.get(url).timeout(_timeout);
    } catch (e) {
      unreachableReason = _reason(e);
      return ProbeResult.unreachable;
    }
    if (resp.statusCode != 200 && resp.statusCode != 401) {
      return ProbeResult.notBasicSwap;
    }
    final Object? body;
    try {
      body = jsonDecode(utf8.decode(resp.bodyBytes));
    } catch (_) {
      return ProbeResult.notBasicSwap;
    }
    if (body is! Map && body is! List) return ProbeResult.notBasicSwap;
    return resp.statusCode == 401 ? ProbeResult.authRequired : ProbeResult.open;
  }

  Future<ConnResult> checkConnection() async {
    try {
      await _get('/json/networks');
      return ConnResult.ok;
    } on ApiException catch (e) {
      if (e.statusCode == 401) return ConnResult.unauthorized;
      if (e.isWalletLocked) return ConnResult.locked;
      return ConnResult.ok;
    } catch (e) {
      unreachableReason = _reason(e);
      return ConnResult.unreachable;
    }
  }

  static String _reason(Object error) => switch (error) {
        SocketException(:final message, :final osError) => osError == null
            ? message
            : '$message (${osError.message})',
        http.ClientException(:final message) => message,
        TimeoutException() => 'No answer within ${_timeout.inSeconds} s.',
        _ => error.toString(),
      };

  Future<void> unlock(String walletPassword) async {
    final data = await _post(
      '/json/unlock',
      {'password': walletPassword},
      timeout: _unlockTimeout,
    );
    if (data is Map && data['success'] == true) return;
    throw ApiException('Unlock failed');
  }

  Future<void> lock() => _post('/json/lock', {}, timeout: _unlockTimeout);

  Future<Map<String, dynamic>> fetchNodeStatus() async {
    final data = await _get('/json/updatestatus');
    return data is Map ? Map<String, dynamic>.from(data) : {};
  }

  /// The node keeps only the last `show_notifications` (10 by default), so a
  /// long sleep misses some. Hidden types reappear after a node restart.
  Future<List<NodeEvent>> fetchNotifications() async {
    final data = await _get('/json/notifications') as List;
    final events = <NodeEvent>[];
    for (final entry in data) {
      if (entry is! List || entry.length < 3) continue;
      final type = NodeEventType.fromId((entry[1] as num?)?.toInt() ?? -1);
      if (type == null) continue;
      events.add(NodeEvent(
        type: type,
        data: entry[2] is Map
            ? Map<String, dynamic>.from(entry[2] as Map)
            : const {},
        stamp: entry[0]?.toString(),
      ));
    }
    return events;
  }

  Future<List<NodeCoin>> fetchCoins() async {
    final data = await _get('/json/coins') as List;
    return [
      for (final entry in data)
        if (entry is Map) NodeCoin.fromJson(entry),
    ];
  }

  static List<T> _listOf<T>(
          dynamic data, T Function(Map<String, dynamic>) parse) =>
      [for (final e in data as List) parse(e as Map<String, dynamic>)];

  static List<Offer> offersFrom(dynamic data) => _listOf(data, Offer.fromJson);

  static List<Bid> bidsFrom(dynamic data) => _listOf(data, Bid.fromJson);

  static List<Wallet> walletsFrom(dynamic data) {
    final wallets = _listOf(data, Wallet.fromJson);
    // Remove once deduped upstream.
    final electrumLtc = wallets.any((w) =>
        w.ticker == 'LTC' && !w.isMweb && w.connectionType == 'electrum');
    return wallets
      ..removeWhere((w) => electrumLtc && w.isMweb)
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  Future<List<Offer>> fetchOffers() async =>
      offersFrom(await _get('/json/offers'));

  /// Answers in the full book's list shape.
  Future<Offer?> fetchOffer(String offerId) async {
    final data = await _get('/json/offers/$offerId') as List;
    if (data.isEmpty) return null;
    return Offer.fromJson(data.first as Map<String, dynamic>);
  }

  Future<List<Offer>> fetchSentOffers() async =>
      offersFrom(await _get(Snapshot.sentOffers.path));

  Future<List<Bid>> fetchBids() async =>
      bidsFrom(await _get(Snapshot.bids.path));

  /// A POST: js_sentbids raises on an empty body.
  Future<List<Bid>> fetchSentBids() async =>
      bidsFrom(await _post(Snapshot.sentBids.path, {}));

  /// Pages of 30, newest first. [filter] is `all`, `swaps`, `mweb`, `blind`,
  /// `anon` or `spark`; the node reads parameters only from the body.
  Future<WalletTxPage> fetchWalletTransactions(
    String ticker, {
    int page = 1,
    String filter = 'all',
  }) async {
    final data = await _post('/json/wallettransactions/$ticker', {
      'page_no': page,
      'filter': filter,
    });
    return WalletTxPage.fromJson(data as Map);
  }

  Future<List<Wallet>> fetchWallets() async =>
      walletsFrom(await _get(Snapshot.wallets.path));

  /// The first walletbalances answer predates a change: the node only starts
  /// its daemon read then, flagging the coin `updating`.
  Stream<List<Wallet>> settlingWallets(List<Wallet> wallets) async* {
    for (var i = 0; i < 3 && !wallets.every((w) => w.settled); i++) {
      await Future.delayed(const Duration(seconds: 5));
      wallets = await fetchWallets();
      yield wallets;
    }
  }

  Future<WalletDetail> fetchWalletDetail(String ticker) async {
    final data = await _get('/json/wallets/$ticker');
    return WalletDetail.fromJson(data as Map<String, dynamic>);
  }

  /// The node only serves stored prices younger than [ttl], refreshed every
  /// 300s; a ttl of 300 comes back empty after any slow or rate-limited round.
  Future<Map<String, double>> fetchCoinPrices(
    List<String> tickers, {
    required String currency,
    int ttl = 300,
    bool refresh = false,
  }) async {
    if (tickers.isEmpty) return {};
    final data = await _post('/json/coinprices', {
      'coins': tickers.join(','),
      'currency_to': currency,
      'ttl': ttl,
      if (refresh) 'refresh': true,
    });
    if (data is! Map) return {};
    final rates = data['rates'];
    if (rates is! Map) return {};
    final parsed = <String, double>{};
    rates.forEach((ticker, rate) {
      final value = double.tryParse(rate.toString());
      if (value != null && value > 0) parsed[ticker.toString()] = value;
    });
    return parsed;
  }

  Future<Map<int, List<PricePoint>>> fetchPriceHistory(List<int> coinIds,
      {required int days}) async {
    final data = await _post('/json/coinhistory', {
      'coins': coinIds.join(','),
      'days': days,
    });
    final series = data is Map ? data['data'] : null;
    if (series is! Map) return {};
    return {
      for (final id in coinIds)
        id: [
          for (final point in (series['$id'] as List?) ?? const [])
            if (point is List && point.length >= 2 &&
                point[0] is num && point[1] is num)
              (
                DateTime.fromMillisecondsSinceEpoch((point[0] as num).toInt()),
                (point[1] as num).toDouble(),
              ),
        ],
    };
  }

  /// The node caches this as the wallet's current deposit address.
  Future<String> newDepositAddress(String ticker) async {
    final data = await _post('/json/wallets/$ticker/nextdepositaddr', {});
    return data.toString();
  }

  Future<String> fetchMwebChange(String ticker) async =>
      (await _get('/json/wallets/$ticker/mwebbalance')).toString();

  Future<String> convertMwebChange(String ticker) async =>
      (await _post('/json/wallets/$ticker/convertmweb', {})).toString();

  Future<void> setEvmAccount(String ticker, int account) =>
      _post('/json/wallets/$ticker/setaccount', {'account': account});

  Future<String> newSmsgAddress(String note) async {
    final data = await _post('/json/smsgaddresses/new', {'addressnote': note});
    return data['new_address'].toString();
  }

  static final _formIdInput = RegExp(r'name="formid"\s+value="([^"]*)"');
  static final _mwebButton = RegExp(r'name="(newmwebaddr_\d+)"');

  /// `newmwebaddress` skips the cache `getWalletInfo` reads, so this posts
  /// the wallet page's form the way the web UI does.
  Future<void> rotateMwebAddress(String ticker) async {
    final page = await _getText('/wallet/$ticker');
    final token = _formIdInput.firstMatch(page)?.group(1);
    final field = _mwebButton.firstMatch(page)?.group(1);
    if (token == null || field == null) {
      throw ApiException('This node cannot issue a new MWEB address.');
    }
    _ok(await _postForm('/wallet/$ticker', {'formid': token, field: '1'}));
  }

  /// Coin daemons reject `.01`: they want a digit before the point.
  static String _amount(String value) {
    final v = value.trim().replaceAll(',', '.');
    return v.startsWith('.') ? '0$v' : v;
  }

  /// Anon and blind wallets must pass their own [typeFrom], or the plain
  /// balance is spent. The ticker stays `PART`: withdraw_coin checks for it.
  Future<String> withdraw({
    required String ticker,
    required String address,
    String? value,
    bool subfee = false,
    bool sweepall = false,
    bool xmrLike = false,
    String? typeFrom,
    String? typeTo,
  }) async {
    final body = <String, dynamic>{'address': address};
    if (xmrLike) {
      body['sweepall'] = sweepall;
      if (!sweepall && value != null) body['value'] = _amount(value);
    } else {
      if (value != null) body['value'] = _amount(value);
      body['subfee'] = subfee;
    }

    final t = ticker.toUpperCase();
    if (t == 'PART') {
      body['type_from'] = typeFrom ?? 'plain';
      body['type_to'] = typeTo ?? 'plain';
    } else if (t == 'LTC' || t == 'FIRO') {
      body['type_from'] = typeFrom ?? 'plain';
    }

    final data = await _post(
      '/json/wallets/$ticker/withdraw',
      body,
      timeout: _sendTimeout,
    );
    return (data as Map<String, dynamic>)['txid'].toString();
  }

  /// [amountFrom] is the coin_from amount (what the taker receives).
  Future<String> placeBid({
    required String offerId,
    required String amountFrom,
    String? amountTo,
    String? bidRate,
    String? prefundedBidTx,
  }) async {
    final body = <String, dynamic>{
      'offer_id': offerId,
      'amount_from': _amount(amountFrom),
    };
    if (amountTo != null) body['amount_to'] = _amount(amountTo);
    if (bidRate != null) body['bid_rate'] = _amount(bidRate);
    if (prefundedBidTx != null) body['prefunded_bid_tx'] = prefundedBidTx;
    final data = await _post('/json/bids/new', body, timeout: _sendTimeout);
    return (data as Map<String, dynamic>)['bid_id'] as String;
  }

  /// The node rejects this when coin_to is XMR-like.
  Future<Map<String, dynamic>> getSubfeeBidTx({
    required String offerId,
    required String amountTo,
    required String bidRate,
  }) async {
    final data = await _post('/json/getsubfeebidtx', {
      'offer_id': offerId,
      'amount_to': _amount(amountTo),
      'bid_rate': _amount(bidRate),
    });
    return data as Map<String, dynamic>;
  }

  /// Exactly one of [receiveAmount], [spendAmount] or [spendMax] sets the
  /// target. [manualOffers] skips the [slipPercent] limit.
  Future<BuyPlan> planMultiBid({
    required int coinFrom,
    required int coinTo,
    String? receiveAmount,
    String? spendAmount,
    bool spendMax = false,
    RateAnchor anchor = RateAnchor.market,
    double slipPercent = 5.0,
    int maxBids = 15,
    List<String> manualOffers = const [],
  }) async {
    final body = <String, dynamic>{
      'coin_from': coinFrom,
      'coin_to': coinTo,
      'anchor': anchor.name,
      'slip_percent': slipPercent,
      'max_bids': maxBids,
    };
    if (receiveAmount != null) body['receive_amount'] = _amount(receiveAmount);
    if (spendAmount != null) body['spend_amount'] = _amount(spendAmount);
    if (spendMax) body['spend_max'] = true;
    if (manualOffers.isNotEmpty) body['manual_offers'] = manualOffers;

    final data = await _post('/json/bids/plan', body);
    return BuyPlan.fromJson(data as Map<String, dynamic>);
  }

  /// [legTimeoutMinutes] is how long a leg ready to lock waits for the rest.
  Future<BulkBidResult> placeMultiBid({
    required List<PlanLeg> legs,
    String? planId,
    int? legTimeoutMinutes,
    int? validMinutes,
  }) async {
    final body = <String, dynamic>{
      'legs': legs.map((l) => l.toLegRequest()).toList(),
    };
    if (planId != null) body['plan_id'] = planId;
    if (legTimeoutMinutes != null) body['plan_leg_timeout'] = legTimeoutMinutes;
    if (validMinutes != null) body['validmins'] = validMinutes;

    final data = await _post('/json/bids/bulk', body, timeout: _sendTimeout);
    return BulkBidResult.fromJson(data as Map<String, dynamic>);
  }

  /// A POST: the node reads options only from the body.
  Future<BidDetail> fetchBid(String bidId) async {
    final data = await _post('/json/bids/$bidId', {'show_extra': true});
    return BidDetail(Map<String, dynamic>.from(data as Map));
  }

  Future<List<BidTimelineEntry>> fetchBidTimeline(String bidId) async {
    final data = await _post('/json/bids/$bidId/states', {'with_events': true});
    if (data is! List) return const [];
    return data
        .whereType<List>()
        .map(BidTimelineEntry.fromJson)
        .toList()
      ..sort((a, b) => a.at.compareTo(b.at));
  }

  Future<void> revokeOffer(String offerId) =>
      _post('/json/revokeoffer/$offerId', {});

  Future<void> acceptBid(String bidId) =>
      _post('/json/bids/$bidId', {'accept': 'true'});

  Future<void> abandonBid(String bidId) =>
      _post('/json/bids/$bidId', {'abandon': 'true'});

  /// The AMM endpoints live outside `/json` and read form-encoded bodies.
  Future<http.Response> _postForm(String path, Map<String, String> fields) =>
      _send(
        'POST',
        path,
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        fields: fields,
      );

  /// In coin_to per coin_from.
  Future<double?> fetchMarketRate(int coinFrom, int coinTo) async {
    final data = await _post('/json/rates', {
      'coin_from': coinFrom,
      'coin_to': coinTo,
    });
    if (data is! Map) return null;
    // Nodes from before multiple oracles name the key `coingecko`.
    final oracle = data['oracle'] ?? data['coingecko'];
    if (oracle is! Map) return null;
    return double.tryParse((oracle['rate_inferred'] ?? '').toString());
  }

  Future<AmmStatus> fetchAmmStatus() async {
    final data = await _get(Snapshot.ammState.path);
    return AmmStatus.fromJson(data as Map<String, dynamic>);
  }

  Future<AmmConfig> fetchAmmConfig() async {
    final html = await _getText(Snapshot.ammPage.path);
    try {
      return AmmConfig.parseHtml(html);
    } on FormatException catch (e) {
      throw ApiException('Could not read the AMM config: ${e.message}');
    }
  }

  Future<void> saveAmmConfig(Map<String, dynamic> config) async {
    final resp = await _postForm('/amm/config', {
      'config_content': jsonEncode(config),
    });
    final data = _parseResponse(resp);
    if (data is Map && data['success'] != true) {
      throw ApiException((data['error'] ?? 'Failed to save AMM config').toString());
    }
  }

  /// `parse_qs` drops blank values, so the action key needs one.
  Future<void> startAmm() => _ammAction({'start': '1'});

  Future<void> stopAmm() => _ammAction({'stop': '1'});

  /// Answers with the rendered page, and 200 even when it skipped the action.
  Future<void> _ammAction(Map<String, String> fields) async {
    final token = _formIdInput.firstMatch(await _getText('/amm'))?.group(1);
    if (token == null) {
      throw ApiException('This node did not issue an AMM form token.');
    }
    final resp = await _postForm('/amm', {...fields, 'formid': token});
    if (resp.statusCode != 200) {
      throw ApiException('HTTP ${resp.statusCode}', statusCode: resp.statusCode);
    }
  }

  Future<void> setAmmAutostart(bool enabled) async => _parseResponse(
      await _postForm('/amm/autostart', {'autostart': '$enabled'}));

  void dispose() => _client.close();
}
