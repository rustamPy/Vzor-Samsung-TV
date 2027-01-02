import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'diag.dart';
import 'kinoton_auto.dart';
import 'loopback.dart';
import 'models.dart';
import 'net.dart';
import 'site_relay.dart';
import 'tizen.dart';
import 'ts_switch.dart';

/// KINOGO's video, read over connections that are held on to.
///
/// From some networks (a VPN's exit in Sweden, 25.12) its storage takes about one connection in
/// six: the rest are never answered. One that is taken opens within a second and then gives
/// 4 MB/s for as long as it is kept. The player opened a new connection for every request and
/// waited 20 s for each, so KINOGO "didn't work" while the site, luckier once, played it. Here
/// short tries follow one another until one is taken; it is then kept, and the player and the
/// downloads read through it piece by piece from this small server on the device.
class KinotonLine {
  /// The best quality a line of [bits] a second keeps up with (its films are about this heavy);
  /// the lowest when none does.
  static StreamVariant? fitting(List<StreamVariant> all, int bits) {
    if (all.isEmpty) return null;
    int need(int h) => h >= 1080 ? 6000000 : h >= 720 ? 3000000 : h >= 480 ? 1500000 : h >= 360 ? 700000 : 400000;
    final sorted = List.of(all)..sort((a, b) => b.height.compareTo(a.height));
    return sorted.firstWhere((v) => need(v.height) <= bits, orElse: () => sorted.last);
  }

  KinotonLine._();
  static final shared = KinotonLine._();

  /// How long the storage is tried before it counts as out of reach.
  static const patience = Duration(seconds: 45);

  /// How long the first connection of a film is waited for: where the storage answers at all it does
  /// within 3 s, on a slow VPN within 7. Less when it kept quiet a moment ago.
  static const _firstContact = Duration(seconds: 12), _again = Duration(seconds: 5);
  DateTime? _quietAt;

  static const _firstPiece = 512 << 10;
  static const _piece = 2 << 20;

  /// The next reads logged with their timings (after each start and jump).
  int _trace = 0;

  /// Bytes that came since the start, to tell a slow line from a silent storage.
  int received = 0;

  HttpServer? _server;
  bool _watching = false;
  Future<void>? _reviving;
  final _hosts = <String, _Host>{};

  /// Servers of the storage that kept quiet lately: a film's qualities lie on different ones, and
  /// from a VPN some are out of reach while others answer (26.12: 1080p's silent, 480p's not).
  final _silent = <String, DateTime>{};
  bool _isSilent(String host) {
    final at = _silent[host];
    return at != null && DateTime.now().difference(at) < const Duration(minutes: 5);
  }
  final _files = <String, _File>{};

  @visibleForTesting
  Future<Socket> Function(String host, int port, bool tls)? dialer;

  Future<void> ensure() async {
    if (_reviving != null) await _reviving;
    _server ??= await _start();
  }

  Future<HttpServer> _start([int port = 0]) async {
    final s = await Loopback.bind(port);
    s.listen(_handle, onError: (Object e) => Diag.log('kinoton', 'server-error', {'error': '$e'}));
    if (!_watching) {
      _watching = true;
      Loopback.onResume(_revive);
    }
    return s;
  }

  Future<void> _revive() => _reviving ??= () async {
        final s = _server;
        if (s == null) return;
        try {
          _server = await Loopback.revived(s, 'kinoton', _start) ?? s;
        } catch (e) {
          _server = null;
          Diag.log('kinoton', 'server-failed', {'error': '$e'});
        }
      }()
          .whenComplete(() => _reviving = null);

  /// The address of [url] on this device.
  Future<String> wrap(String url) async {
    await ensure();
    return 'http://127.0.0.1:${_server!.port}/k/${base64Url.encode(utf8.encode(url))}/film.mp4';
  }

  /// [wrap] once the file has begun to come. [token] and [height] get the real file of that
  /// quality: the page gives 720.mp4 under "1080p", the 1080 one is only in its download list.
  Future<String> open(String url, {String? token, int? height, bool Function()? gone}) async {
    final began = DateTime.now();
    if (token != null && height != null && !url.endsWith('/$height.mp4')) {
      url = await _listed(token, height) ?? url;
    }
    final f = _file(url);
    if (f.head == null) {
      final (bytes, total) = await _read(f, 0, _firstPiece - 1, gone);
      f
        ..head = bytes
        ..total = total;
    }
    Diag.log('kinoton', 'line-open', {'file': Uri.parse(url).pathSegments.last, 'mb': f.total >> 20, 'host': f.at?.host, 'ms': Diag.ms(began)});
    return wrap(url);
  }

  /// The film as a list of pieces ([hls]), once the list has come: for watching. The plain file
  /// has 20-30 MB of index before its first picture, the list is 60 KB (26.12).
  Future<String> openList(String hls, {String? token, int? height, bool Function()? gone}) {
    _auto = null;
    return _openList(hls, token: token, height: height, gone: gone);
  }

  /// The film in two qualities behind one list: see [_Auto]. Opens as soon as the [light] one's list
  /// is here; the [best] one joins when its own is. [alone]: they turned out to be cut differently.
  Future<String> openAuto({required StreamVariant light, required StreamVariant best, String? token, bool Function()? gone, void Function()? alone}) async {
    final String address;
    try {
      address = await _openList(light.hls, token: token, height: light.height, gone: gone);
    } catch (e) {
      if (gone?.call() ?? false) rethrow;
      Diag.log('kinoton', 'auto-no-light', {'error': '$e'});
      return openList(best.hls, token: token, height: best.height, gone: gone);
    }
    final list = _listOf(address);
    if (list == null) return address;
    if (_auto?.list != list || _auto!.alone) {
      final a = _auto = _Auto(list, _pieces[list]!, _starts[list]!, light.height, best.height);
      // Read ahead of time as a next episode: those are the light ones.
      for (final (i, u) in a.low.indexed) {
        if (_coming.containsKey(u)) a.begins[i] = a.ends[i] = false;
      }
    }
    final a = _auto!;
    if (a.high == null) unawaited(_addBest(a, best, token, alone));
    return address;
  }

  Future<void> _addBest(_Auto a, StreamVariant best, String? token, void Function()? alone) async {
    for (var tries = 0; tries < 4; tries++) {
      if (tries > 0) await Future<void>.delayed(const Duration(seconds: 15));
      bool gone() => !identical(_auto, a);
      if (gone() || a.high != null) return;
      try {
        final list = _listOf(await _openList(best.hls, token: token, height: best.height, gone: gone));
        if (gone() || list == null) return;
        final pieces = _pieces[list]!, starts = _starts[list]!;
        final same = pieces.length == a.low.length && [for (final (i, t) in starts.indexed) (t - a.starts[i]).abs()].every((d) => d < .05);
        Diag.log('kinoton', 'auto', {'pieces': pieces.length, 'same': same});
        if (same) {
          a.high = pieces;
        } else {
          _auto = null;
          alone?.call();
        }
        return;
      } catch (e) {
        Diag.log('kinoton', 'auto-no-best', {'error': '$e'});
      }
    }
  }

  _Auto? _auto;

  /// The quality at [at] of the film played by [address], when it changes by itself.
  int? autoHeight(String address, Duration at) {
    final a = _auto;
    if (a == null || _listOf(address) != a.list) return null;
    return a.begins[_pieceAt(a.list, at)] ?? false ? a.best : a.light;
  }

  /// The player stands still at [at] though the film is here, next to a change of quality: it can't
  /// take one. From here on the film comes in the better quality only. False: that is not why.
  bool stuckOnChange(String address, Duration at) {
    final a = _auto;
    if (a == null || a.alone || a.high == null || _listOf(address) != a.list) return false;
    final i = _pieceAt(a.list, at);
    if (![for (var n = i - 1; n <= i + 3; n++) n].any((n) => a.sent.contains(n) && a.changes(n))) return false;
    a.alone = true;
    _next.clear();
    _wanted = null;
    _coming.removeWhere((_, p) => p.done && p.waiting == 0);
    a.forget((_) => false);
    Diag.log('kinoton', 'auto-off', {'at': at.inSeconds});
    return true;
  }

  /// Seconds of film between the picture and piece [i].
  double _readyFor(_Auto a, int i) => max(0, a.starts[i] - a.at.inMilliseconds / 1000);

  double _long(_Auto a, int i) => i + 1 < a.starts.length ? a.starts[i + 1] - a.starts[i] : 6;

  /// Piece [i] in the quality the line carries now, joined to the one before it.
  Future<Uint8List> _autoPiece(_Auto a, int i, _Piece p, bool Function() gone) async {
    final was = a.ends[i - 1], next = a.begins[i + 1];
    final ready = _readyFor(a, i);
    final high = a.high != null && (a.alone || (next ?? a.pilot.high(was: was, ready: ready)));
    a.begins[i] = was ?? high;
    a.ends[i] = high;

    Future<Uint8List> get(bool high, int n, {_Piece? into, bool Function()? drop}) async {
      final q = into ?? _Piece();
      final b = (await _read(_File(high ? a.high![n] : a.low[n]), 0, null, gone, q, drop)).$1;
      // From its first bytes on, and a little for the asking.
      if (q.began != null) a.pilot.came(high, b.length, _long(a, n), DateTime.now().difference(q.began!) + const Duration(milliseconds: 300));
      return b;
    }

    void note(String what) => Diag.log('kinoton', 'auto-$what', {
          'n': i,
          'ready': ready.round(),
          'mbit': ((a.pilot.speed ?? 0) * 8 / 1e6).toStringAsFixed(1),
          'need': ((a.pilot.need ?? 0) * 8 / 1e6).toStringAsFixed(1),
        });

    if (high && was != false || a.alone && high) {
      final began = DateTime.now();
      var left = false;
      bool drop() {
        if (left) return true;
        if (a.alone) return false;
        double since(DateTime t) => DateTime.now().difference(t).inMilliseconds / 1000;
        return left = a.pilot.late(
            waited: since(began), quiet: since(p.last ?? began), got: p.length, due: p.due, ready: _readyFor(a, i));
      }

      // Given to the player only whole: one begun could no longer be changed for a lighter one.
      p.hold = !a.alone;
      final late = Completer<Uint8List>();
      // Looked at by the clock: a silent server gives no occasion to.
      final watch = Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (!late.isCompleted && drop()) late.completeError(const HttpException('late'));
      });
      try {
        a.begins[i] = true;
        return await Future.any([get(true, i, into: p, drop: drop), late.future]);
      } catch (e) {
        if (gone() || p.sent || a.alone) rethrow;
        if (e is _Refused) a.high = null;
        p.restart();
        p.due = -1;
        note(left ? 'late' : 'failed');
      } finally {
        watch.cancel();
        p.hold = false;
      }
      a.begins[i] = was ?? false;
      a.ends[i] = false;
    } else if (high) {
      // Up: the light one until a whole picture, the better one from it on. The player at the door
      // already is given the light one.
      final light = await get(false, i);
      Uint8List? joined;
      try {
        joined = switchTs(light, await get(true, i, drop: () => p.waiting > 0));
      } catch (e) {
        if (gone()) rethrow;
        if (e is _Refused) a.high = null;
      }
      a.begins[i] = false;
      a.ends[i] = joined != null;
      note(joined != null ? 'up' : 'not-up');
      if (joined == null) a.pilot.fell();
      return joined ?? light;
    }
    if (was == true) {
      a.pilot.fell();
      note('down');
      await _turnDown(a, i - 1, get, () => gone() || p.waiting > 0);
      a.begins[i] = false;
    }
    try {
      return await get(false, i, into: p);
    } catch (_) {
      // The light one's server is out of reach: the other quality lies on another.
      if (gone() || p.sent || a.high == null) rethrow;
      p.restart();
      p.due = -1;
      final b = await get(true, i, into: p);
      a.begins[i] = a.ends[i] = true;
      return b;
    }
  }

  /// The last better piece, not taken by the player yet, goes over to the light quality at its end.
  Future<void> _turnDown(_Auto a, int n, Future<Uint8List> Function(bool, int, {_Piece? into, bool Function()? drop}) get, bool Function() leave) async {
    final held = _coming[a.low[n]];
    bool taken() => a.sent.contains(n) || held!.waiting > 0 || !identical(_coming[a.low[n]], held);
    if (held == null || !held.done || a.begins[n] != true || taken()) return;
    try {
      final light = await get(false, n, drop: () => leave() || taken());
      final joined = switchTs(held.from(0), light);
      if (joined == null || taken()) return;
      held.finish(joined);
      a.ends[n] = false;
    } catch (_) {} // the change shows then, for a moment
  }

  /// The beginning of what is likely watched next: its list and first pieces, kept until then.
  Future<void> prepare(StreamVariant v, {StreamVariant? best, String? token}) async {
    final began = DateTime.now();
    _prepared.clear();
    final list = _listOf(await _openList(v.hls, token: token, height: v.height));
    if (list == null) return;
    final first = _pieces[list]!.take(2).toList();
    _prepared.addAll(first);
    if (best != null) {
      unawaited(_openList(best.hls, token: token, height: best.height).then((_) {}, onError: (Object _) {}));
    }
    for (final u in first) {
      if (!_prepared.contains(u)) return;
      await _pieceFor(u).bytes;
    }
    Diag.log('kinoton', 'prepared', {'height': v.height, 'ms': Diag.ms(began)});
  }

  final _prepared = <String>{};

  Future<String> _openList(String hls, {String? token, int? height, bool Function()? gone}) async {
    final began = DateTime.now();
    final tries = [hls];
    if (token != null && height != null && !hls.contains('/$height.mp4')) {
      final own = await _listed(token, height);
      if (own != null) tries.insert(0, listAt(own, like: hls));
    }
    for (final u in tries) {
      try {
        final f = _file(u);
        if (f.head == null) {
          final (bytes, _) = await _read(f, 0, null, gone);
          if (!utf8.decode(bytes, allowMalformed: true).trimLeft().startsWith('#EXTM3U')) throw const HttpException('no list');
          f.head = bytes;
        }
        Diag.log('kinoton', 'list-open', {'file': Uri.parse(u).pathSegments.last, 'host': f.at?.host, 'ms': Diag.ms(began)});
        _trace = 6;
        await ensure();
        return _pieceAddress(u, 'film.m3u8');
      } on _Refused catch (e) {
        Diag.log('kinoton', 'list-refused', {'file': Uri.parse(u).pathSegments.last, 'status': e.status});
        if (u == tries.last) rethrow;
      }
    }
    throw const HttpException('no list');
  }

  static Stream<List<int>> _stalling(Stream<List<int>> s, int Function() seconds) async* {
    final it = StreamIterator(s);
    try {
      while (await it.moveNext().timeout(Duration(seconds: seconds()))) {
        yield it.current;
      }
    } finally {
      it.cancel().ignore();
    }
  }

  /// The heights of [all] whose servers give their film: each quality lies on a server of its own,
  /// and a VPN may reach one of five. Their lists stay in memory, so opening one is quick then.
  Future<Set<int>> reachable(List<StreamVariant> all, {String? token, bool Function()? gone}) async {
    final ok = <int>{};
    await Future.wait([
      for (final v in all)
        if (v.hls.contains('.m3u8'))
          _openList(v.hls, token: token, height: v.height, gone: gone)
              .timeout(const Duration(seconds: 15))
              .then((_) => ok.add(v.height), onError: (Object _) => false),
    ]);
    Diag.log('kinoton', 'reachable', {'of': [for (final v in all) v.height], 'ok': ok.toList()});
    return ok;
  }

  /// The address of the list [hls] on this device, not asked for yet.
  Future<String> wrapList(String hls) async {
    await ensure();
    return _pieceAddress(hls, 'film.m3u8');
  }

  /// The list of pieces the storage makes of a plain file. One file can hold several voices, and only
  /// the list's name tells them apart ("manifest-v1-a7.m3u8" is the seventh): taken from [like], the
  /// link of the voice chosen. Plain "manifest.m3u8" is the first one: English played in Russian (1.01).
  @visibleForTesting
  static String listAt(String mp4, {String like = ''}) {
    final name = RegExp(r':hls:([^/?]+\.m3u8)').firstMatch(like)?.group(1) ?? 'manifest.m3u8';
    final q = mp4.indexOf('?');
    return q < 0 ? '$mp4:hls:$name' : '${mp4.substring(0, q)}:hls:$name${mp4.substring(q)}';
  }

  String _pieceAddress(String url, String name, [String of = '']) =>
      'http://127.0.0.1:${_server!.port}/h/${base64Url.encode(utf8.encode(url))}/$name${of.isEmpty ? '' : '?of=${of.hashCode}'}';

  /// The pieces of each list opened, in their order, by its link.
  final _pieces = <String, List<String>>{};

  /// Pieces on their way or just come, and which ones are read ahead for each list.
  final _coming = <String, _Piece>{};
  final _next = <String, List<String>>{};
  bool _isNext(String url) => _next.values.any((l) => l.contains(url));

  /// How many pieces are kept ready ahead, read one by one: a TV's own player keeps little in
  /// reserve, and the storage now and then lets a piece wait (5 of them, 27 s, were not enough). Several at once came no faster on a
  /// TV, and the one waited for came later (1.1). mpv has a reserve of its own.
  @visibleForTesting
  static int ahead = Tizen.on ? tvAhead : 1;
  static const tvAhead = 24;

  /// The reserve of a TV in bytes, whichever comes first: about a minute of a heavy 1080p film, two of
  /// a light one, and what was just watched, for a jump back.
  static const _aheadBytes = 48 << 20, _behindBytes = 16 << 20;

  /// The pieces after the one the player is at, nearest first.
  void _fill(String of) {
    final l = _next[of] ?? const <String>[];
    if (l.any((u) => _coming[u]?.done == false)) return;
    var held = 0;
    for (final (i, u) in l.indexed) {
      final had = _coming[u];
      if (had != null) {
        held += had.length;
        continue;
      }
      // Room for one more of the same size.
      if (i > 0 && held + held ~/ i > _aheadBytes) return;
      _pieceFor(u).bytes.then((_) => _fill(of), onError: (Object _) {
        // The player gets to it later than this: tried again meanwhile.
        Timer(const Duration(seconds: 2), () => _fill(of));
      }).ignore();
      return;
    }
  }

  /// Where the player is about to jump: its pieces are on their way before it asks for them, and
  /// nothing is read ahead of the place it leaves.
  ({String of, List<String> pieces, DateTime at})? _wanted;
  List<String> get _wantedNow {
    final w = _wanted;
    return w == null || DateTime.now().difference(w.at) > const Duration(seconds: 30) ? const [] : w.pieces;
  }

  /// The list behind [address] when it is one of this server's, else null.
  String? _listOf(String address) {
    final u = Uri.tryParse(address);
    if (u == null || u.host != '127.0.0.1' || u.port != _server?.port) return null;
    final seg = u.pathSegments;
    if (seg.length != 3 || seg.first != 'h') return null;
    final url = utf8.decode(base64Url.decode(seg[1]));
    if (!_pieces.containsKey(url)) {
      final f = _files[url];
      if (f?.head == null) return null;
      _readList(url, f!);
    }
    return url;
  }

  int _pieceAt(String url, Duration at) {
    final starts = _starts[url] ?? const <double>[];
    final t = at.inMilliseconds / 1000;
    var i = 0;
    while (i + 1 < starts.length && starts[i + 1] <= t) {
      i++;
    }
    return i;
  }

  /// The player playing [address] goes to [at].
  Future<void> expect(String address, Duration at) async {
    final url = _listOf(address);
    final all = _pieces[url] ?? const <String>[];
    if (url == null || all.isEmpty) return;
    final a = _auto;
    if (a != null && a.list == url) {
      a.at = at;
      a.forget((i) => _coming.containsKey(a.low[i]));
    }
    final mine = _wanted = (of: url, pieces: all.skip(_pieceAt(url, at)).take(3).toList(), at: DateTime.now());
    for (final u in mine.pieces) {
      if (!identical(_wanted, mine)) return;
      try {
        await _pieceFor(u).bytes;
      } catch (_) {
        return; // the player asks for it itself
      }
    }
  }

  /// How far from [at] the film played by [address] is on this device already.
  Duration readyUntil(String address, Duration at) {
    final url = _listOf(address);
    if (url != null && _auto?.list == url) _auto!.at = at;
    final all = _pieces[url] ?? const <String>[], starts = _starts[url] ?? const <double>[];
    if (starts.length != all.length || all.isEmpty) return at;
    var i = _pieceAt(url!, at);
    if (_coming[all[i]]?.done != true) return at;
    while (i + 1 < all.length && _coming[all[i + 1]]?.done == true) {
      i++;
    }
    final end = i + 1 < starts.length ? Duration(milliseconds: (starts[i + 1] * 1000).round()) : at;
    return end > at ? end : at;
  }

  /// The film was closed: its reserve is let go of.
  /// [all]: also what was made ready to be watched next.
  void letGo({bool all = false}) {
    if (all) {
      _prepared.clear();
      _auto = null;
    }
    _wanted = null;
    _next.clear();
    _coming.removeWhere((u, p) => p.done && p.waiting == 0 && !_prepared.contains(u));
    final a = _auto;
    a?.forget((i) => _coming.containsKey(a.low[i]));
  }

  _Piece _pieceFor(String url, {bool wait = false}) {
    final had = _coming.remove(url);
    if (had != null) {
      _coming[url] = had; // the latest used last
      return had..waiting += wait ? 1 : 0;
    }
    final p = _coming[url] = _Piece()..waiting = wait ? 1 : 0;
    // Let go when nobody waits for it and it is no longer the next one (the player jumped).
    bool gone() => p.waiting == 0 && !_isNext(url) && !_wantedNow.contains(url) && !_prepared.contains(url);
    final a = _auto, i = a?.index[url];
    p.bytes = i == null ? _read(_File(url), 0, null, gone, p).then((x) => x.$1) : _autoPiece(a!, i, p, gone);
    p.bytes.then((b) => p.finish(b), onError: (Object _) {
      p.fail();
      if (identical(_coming[url], p)) _coming.remove(url);
    }).ignore();
    return p;
  }

  /// What is waited for and what comes next stays in memory, and on a TV what was just watched.
  void _tidy(String now) {
    var behind = ahead > 1 ? _behindBytes : 0;
    final keep = _wantedNow;
    for (final e in _coming.entries.toList().reversed) {
      final p = e.value;
      if (!p.done || p.waiting > 0 || e.key == now || _isNext(e.key) || keep.contains(e.key) || _prepared.contains(e.key)) continue;
      behind -= p.length;
      if (behind < 0) _coming.remove(e.key);
    }
  }

  /// When each piece of a list begins, in seconds.
  final _starts = <String, List<double>>{};

  /// The list with this server's addresses for its pieces, which are noted with their places.
  List<String> _readList(String url, _File f) {
    final base = f.at ?? Uri.parse(url);
    final pieces = <String>[], starts = <double>[];
    var at = 0.0, long = 0.0;
    final out = [
      for (final l in const LineSplitter().convert(utf8.decode(f.head!, allowMalformed: true)))
        if (l.trim().isEmpty || l.startsWith('#')) () {
          if (l.startsWith('#EXTINF:')) long = double.tryParse(l.substring(8).split(',').first.trim()) ?? 0;
          return l;
        }() else () {
          // "./1080.mp4:hls:seg-1…": a colon in it, so not to be read as a link of its own.
          final u = '${base.resolve(l.trim().startsWith('http') || l.contains('/') ? l.trim() : './${l.trim()}')}';
          pieces.add(u);
          starts.add(at);
          at += long;
          return _pieceAddress(u, 'piece.ts', url);
        }(),
    ];
    _pieces.remove(url);
    _pieces[url] = pieces;
    _starts[url] = starts;
    if (_pieces.length > 6) _starts.remove(_pieces.keys.first);
    if (_pieces.length > 6) _pieces.remove(_pieces.keys.first);
    return out;
  }

  /// The list for the player, or one of its pieces; the piece after it is fetched meanwhile.
  Future<void> _serveList(HttpRequest req, String url, String of) async {
    final res = req.response;
    if (Uri.parse(url).path.endsWith('.m3u8')) {
      final f = _file(url);
      f.head ??= (await _read(f, 0, null)).$1;
      final body = utf8.encode(_readList(url, f).join('\n'));
      res.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
      res.headers.contentLength = body.length;
      res.add(body);
      return res.close();
    }
    final all = _pieces.entries.where((e) => '${e.key.hashCode}' == of).firstOrNull?.value ?? const <String>[];
    final i = all.indexOf(url);
    final next = i < 0 ? const <String>[] : all.skip(i + 1).take(ahead).toList();
    if (next.isEmpty) {
      _next.remove(of);
    } else {
      // A TV plays one film at a time: the reserve is this one's.
      if (ahead > 1) _next.clear();
      _next[of] = next;
    }
    if (_wantedNow.contains(url)) _wanted = null; // there now
    _prepared.remove(url);
    final a = _auto?.list.hashCode.toString() == of ? _auto : null;
    final p = _pieceFor(url, wait: true);
    if (a != null && i >= 0) a.sent.add(i);
    void onward() {
      if (identical(_next[of], next) && _wantedNow.isEmpty) _fill(of);
    }
    // Its own connection from here on, to know when the player has gone (it jumped).
    // ffmpeg asks "from byte 0", and after a break from where it stood.
    final from = int.tryParse(RegExp(r'bytes=(\d+)-').firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '')?.group(1) ?? '') ?? 0;
    var waits = true;
    void done() {
      if (waits) p.waiting--;
      waits = false;
    }
    try {
      res.persistentConnection = false;
      final sock = await res.detachSocket(writeHeaders: false);
      sock.listen((_) {}, onError: (Object _) => done(), onDone: done, cancelOnError: true);
      sock.done.then((_) => done(), onError: (Object _) => done()).ignore();
      var begun = false;
      try {
        p.bytes.then((_) => onward(), onError: (Object _) {}).ignore();
        // Passed on as it comes: waited for whole, a 1080p piece held the picture back for seconds.
        while ((p.due < 0 || p.hold) && !p.over) {
          await p.more;
        }
        if (p.due < 0) await p.bytes; // failed, or came without its length told
        final total = p.done ? p.length : p.due;
        var pos = from > 0 && from < total ? from : 0;
        final head = pos == 0
            ? 'HTTP/1.1 200 OK\r\n'
            : 'HTTP/1.1 206 Partial Content\r\nContent-Range: bytes $pos-${total - 1}/$total\r\n';
        while (p.length <= pos && !p.over) {
          await p.more;
        }
        if (!p.done && p.over) await p.bytes;
        p.sent = true;
        sock.add(utf8.encode('${head}Content-Type: video/mp2t\r\nContent-Length: ${total - pos}\r\nConnection: close\r\n\r\n'));
        begun = true;
        while (pos < total && waits) {
          final part = p.from(pos);
          if (part.isEmpty) {
            if (p.over) await p.bytes;
            await p.more;
            continue;
          }
          await sock.addStream(Stream.value(part));
          pos += part.length;
        }
        await sock.flush();
        await sock.close();
      } catch (e) {
        if (waits) {
          Diag.log('kinoton', 'piece-failed', {'n': i, 'error': '$e'});
          // Begun, it is cut short: fewer bytes than promised say so.
          if (!begun) sock.add(utf8.encode('HTTP/1.1 504 Gateway Timeout\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'));
          await sock.flush().catchError((Object _) {});
        }
        sock.destroy();
      }
    } finally {
      done();
      _tidy(url);
    }
  }

  /// The link of [height] in the player's own download list.
  Future<String?> _listed(String token, int height) async {
    final known = _links[(token, height)];
    if (known != null && DateTime.now().difference(known.$2) < const Duration(minutes: 10)) return known.$1;
    final url = await _askListed(token, height);
    if (url != null) _links[(token, height)] = (url, DateTime.now());
    return url;
  }

  final _links = <(String, int), (String, DateTime)>{};

  Future<String?> _askListed(String token, int height) async {
    final c = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..connectionFactory = Dns.connectV4;
    try {
      final req = await c.postUrl(Uri.parse('https://player.kinoton.cc/api/download')).timeout(const Duration(seconds: 8));
      Net.headers(Provider.kinoton).forEach(req.headers.set);
      req.headers.contentType = ContentType.json;
      req.headers.set('Origin', 'https://player.kinoton.cc');
      req.write(jsonEncode({'file': token}));
      final r = await req.close().timeout(const Duration(seconds: 8));
      final body = await r.transform(utf8.decoder).join().timeout(const Duration(seconds: 8));
      return listed(body, height);
    } catch (e) {
      Diag.log('kinoton', 'list-failed', {'error': '$e'});
      return null;
    } finally {
      c.close(force: true);
    }
  }

  @visibleForTesting
  static String? listed(String body, int height) {
    final j = jsonDecode(body);
    if (j is! List) return null;
    for (final x in j) {
      if (x is Map && '${x['quality']}' == '${height}p' && x['url'] is String) return x['url'] as String;
    }
    return null;
  }

  _File _file(String url) {
    final f = _files.remove(url) ?? _File(url);
    _files[url] = f; // the latest last; the old ones let go of their beginnings
    if (_files.length > 6) _files.remove(_files.keys.first);
    return f;
  }

  /// Bytes [a]..[b] of [f] (fewer at its end) and its whole size; all of it when [b] is null.
  Future<(Uint8List, int)> _read(_File f, int a, int? b, [bool Function()? left, _Piece? into, bool Function()? drop]) async {
    bool gone() => (left?.call() ?? false) || (drop?.call() ?? false);
    final quiet = _quietAt != null && DateTime.now().difference(_quietAt!) < const Duration(minutes: 5);
    var until = DateTime.now().add(f.head != null || dialer != null ? patience : quiet ? _again : _firstContact);
    Object last = TimeoutException('KINOGO');
    var hops = 0;
    // What came before a connection got stuck is kept: the rest is asked for from there.
    final out = BytesBuilder();
    final began = DateTime.now();
    while (DateTime.now().isBefore(until)) {
      if (gone()) throw const HttpException('left');
      final u = f.at ?? Uri.parse(f.url);
      final host = _hosts.putIfAbsent('${u.scheme}://${u.host}:${u.port}', () => _Host(u, () => dialer));
      final _Line line;
      try {
        // Nothing of the file yet: another quality may lie on a server that answers.
        if (f.at != null && f.head == null && _isSilent(u.host)) throw KinotonAway(u.host);
        final soon = DateTime.now().add(Duration(seconds: f.head == null ? 13 : 20));
        line = await host.take(f.at != null && soon.isBefore(until) ? soon : until, gone);
      } on TimeoutException catch (e) {
        // The server the storage named keeps quiet: it may name another.
        if (f.at != null) {
          _silent[u.host] = DateTime.now();
          f.at = null;
          if (f.head == null) throw KinotonAway(u.host);
        } else if (f.head == null && !gone()) {
          _quietAt = DateTime.now();
        }
        last = e;
        continue;
      }
      _quietAt = null;
      until = began.add(patience);
      var good = false;
      int? onLine;
      final got = DateTime.now();
      // Given up, its connection is closed at once: silent, it would hold a place for many seconds.
      final given = drop == null ? null : Timer.periodic(const Duration(milliseconds: 300), (t) {
        if (!drop()) return;
        t.cancel();
        line.client.close(force: true);
      });
      try {
        final req = await line.client.getUrl(u).timeout(const Duration(seconds: 8));
        req.followRedirects = false;
        Net.headers(Provider.kinoton).forEach(req.headers.set);
        req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        final from = a + out.length;
        final ranged = b != null || out.isNotEmpty;
        if (ranged) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-${b ?? ''}');
        final asked = DateTime.now();
        final r = await req.close().timeout(host.patience);
        host.answered(DateTime.now().difference(asked));
        if (r.isRedirect) {
          final to = r.headers.value(HttpHeaders.locationHeader);
          await r.drain<void>().timeout(const Duration(seconds: 8));
          good = true;
          if (to == null || ++hops > 5) throw const _Refused(502);
          f.at = u.resolve(to);
          Diag.log('kinoton', 'sent-on', {'from': u.host, 'to': f.at!.host, 'ms': Diag.ms(got)});
          continue;
        }
        if (b == null && ranged && r.statusCode == HttpStatus.ok) {
          out.clear(); // it gives no parts
          if (!(drop?.call() ?? false)) into?.restart();
        }
        if (r.statusCode != HttpStatus.partialContent && !(b == null && r.statusCode == HttpStatus.ok)) {
          // Not a server's bad moment but its answer: the link is old, or from another address.
          if (r.statusCode < 500) throw _Refused(r.statusCode);
          throw HttpException('HTTP ${r.statusCode}');
        }
        final total = int.tryParse('${r.headers.value(HttpHeaders.contentRangeHeader)}'.split('/').last) ?? 0;
        final due = r.contentLength < 0 ? -1 : out.length + r.contentLength;
        // Given up meanwhile, it is no longer its to fill.
        bool mine() => !(drop?.call() ?? false);
        if (due >= 0 && mine()) into?.due = due;
        // Every connection standing still after exactly 16 KB: something on the way (some VPNs')
        // lets no more through to this server, however often it is tried (26.12).
        onLine = 0;
        await for (final x in _stalling(r, () => onLine! < 20000 ? 4 : 6)) {
          onLine = onLine! + x.length;
          out.add(x);
          if (!mine()) throw const HttpException('left');
          into?.add(x);
          received += x.length;
        }
        if (b == null ? out.isEmpty || due >= 0 && out.length != due : total <= 0 || out.length != min(b + 1, total) - a) throw const HttpException('cut short');
        good = true;
        _silent.remove(u.host);
        if (_trace > 0) {
          _trace--;
          Diag.log('kinoton', 'read', {'at': a >> 10, 'kb': out.length >> 10, 'line': Diag.ms(began) - Diag.ms(got), 'ms': Diag.ms(got)});
        }
        return (out.takeBytes(), total);
      } on _Refused {
        rethrow;
      } catch (e) {
        last = e;
        Diag.log('kinoton', 'line-lost', {'host': u.host, 'at': a >> 10, 'kb': out.length >> 10, 'ms': Diag.ms(got), 'error': '$e'});
        if (e is TimeoutException && onLine != null && onLine > 12000 && onLine < 20000 && f.at != null && f.head == null) {
          _silent[u.host] = DateTime.now();
          throw KinotonAway(u.host);
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
      } finally {
        given?.cancel();
        host.give(line, good);
      }
    }
    throw last;
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    var begun = false;
    var left = false;
    Socket? out;
    try {
      final seg = req.uri.pathSegments;
      if (seg.length > 1 && seg.first == 'h') {
        return await _serveList(req, utf8.decode(base64Url.decode(seg[1])), req.uri.queryParameters['of'] ?? '');
      }
      if (seg.length < 2 || seg.first != 'k') {
        res.statusCode = HttpStatus.notFound;
        return await res.close();
      }
      final url = utf8.decode(base64Url.decode(seg[1]));
      final f = _file(url);
      final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '');
      var pos = m == null ? 0 : int.parse(m.group(1)!);
      if (f.head == null) {
        final (bytes, total) = await _read(f, 0, _firstPiece - 1, () => left);
        f
          ..head = bytes
          ..total = total;
      }
      final total = f.total;
      final end = m == null || m.group(2)!.isEmpty ? total - 1 : min(int.parse(m.group(2)!), total - 1);
      if (pos >= total || end < pos) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        return await res.close();
      }
      res.statusCode = m == null ? HttpStatus.ok : HttpStatus.partialContent;
      res.headers.contentType = ContentType('video', 'mp4');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.headers.contentLength = end - pos + 1;
      if (m != null) res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $pos-$end/$total');
      begun = true;
      _trace = 6;
      Diag.log('kinoton', 'asked', {'at': pos >> 10, 'to': end >> 10});
      if (req.method == 'HEAD') return await res.close();
      // The connection itself from here on: HttpResponse doesn't tell when the player has gone, and
      // after every jump the old place was read on and on, taking the lines from the new one.
      res.persistentConnection = false;
      final sock = out = await res.detachSocket();
      void closed() => left = true;
      sock.listen((_) {}, onError: (Object _) => closed(), onDone: closed, cancelOnError: true);
      sock.done.then((_) => closed(), onError: (Object _) => closed()).ignore();
      final head = f.head!;
      if (pos < head.length) {
        final to = min(end + 1, head.length);
        await sock.addStream(Stream.value(Uint8List.sublistView(head, pos, to)));
        pos = to;
      }
      // Small at first, so a jump shows its picture soon.
      var size = _firstPiece;
      Future<(Uint8List, int)>? next;
      while (pos <= end && !left) {
        final to = min(pos + size - 1, end);
        final (bytes, _) = await (next ?? _read(f, pos, to, () => left));
        pos += bytes.length;
        size = min(_piece, size * 2);
        // The piece after it comes while this one is being taken.
        next = pos > end ? null : _read(f, pos, min(pos + size - 1, end), () => left);
        next?.ignore();
        await sock.addStream(Stream.value(bytes));
      }
      await sock.flush();
      await sock.close();
      sock.destroy();
    } catch (e) {
      if (!left) Diag.log('kinoton', 'line-failed', {'error': '$e', 'begun': begun});
      try {
        // Begun, it is cut short (fewer bytes than promised): the reader sees the rest is missing.
        if (out != null) return out.destroy();
        if (!begun) res.statusCode = e is _Refused ? e.status : HttpStatus.gatewayTimeout;
        await res.close();
      } catch (_) {}
    }
  }
}

/// The qualities whose servers answered ([KinotonLine.reachable]), for one dub of one episode ([key]).
class Reach {
  Reach(this.key, this.heights, [DateTime? at]) : at = at ?? DateTime.now();
  final String? key;
  final Set<int> heights;
  final DateTime at;

  /// What [r] says of the dub [key] now; null when it is of another one, or older than 5 minutes.
  static Set<int>? of(Reach? r, String? key) =>
      r != null && r.key == key && DateTime.now().difference(r.at) < const Duration(minutes: 5) ? r.heights : null;

  /// After [height] failed and the servers were asked ([now]): nothing is left to try when none answers,
  /// or when this one does as it did [before], and still did not open.
  static bool over(int? height, {required Set<int> now, Set<int>? before}) =>
      now.isEmpty || now.contains(height) && (before?.contains(height) ?? false);
}

/// The server this file lies on is out of reach; another quality may lie on another one.
class KinotonAway implements Exception {
  const KinotonAway(this.host);
  final String host;
  @override
  String toString() => '$host не отвечает';
}

class _Refused implements Exception {
  const _Refused(this.status);
  final int status;
  @override
  String toString() => 'HTTP $status';
}

/// A piece on its way or come whole, readable from any place as it comes.
class _Piece {
  late final Future<Uint8List> bytes;
  int waiting = 0;

  /// When its first and last bytes came; whether the player has begun to get it.
  DateTime? began, last;
  bool sent = false;

  /// Not for the player until it is whole.
  bool hold = false;

  /// Its whole length, once told.
  int due = -1;
  bool over = false;
  Uint8List? _whole;
  final _parts = <List<int>>[];
  int _got = 0;
  Completer<void> _news = Completer();

  bool get done => _whole != null;
  int get length => _whole?.length ?? _got;

  /// Something came, or nothing more will.
  Future<void> get more => over ? Future.value() : _news.future;

  void _tell() {
    final c = _news;
    _news = Completer();
    c.complete();
  }

  void add(List<int> x) {
    last = DateTime.now();
    began ??= last;
    _parts.add(x);
    _got += x.length;
    _tell();
  }

  /// It is being sent from its beginning again: the same bytes, so readers wait where they are.
  void restart() {
    _parts.clear();
    _got = 0;
  }

  void finish(Uint8List b) {
    _whole = b;
    due = b.length;
    over = true;
    restart();
    _tell();
  }

  void fail() {
    over = true;
    _tell();
  }

  /// What is here from [pos] on; empty when nothing yet.
  Uint8List from(int pos) {
    final w = _whole;
    if (w != null) return Uint8List.sublistView(w, pos);
    if (pos >= _got) return Uint8List(0);
    final out = BytesBuilder(copy: false);
    var at = 0;
    for (final x in _parts) {
      if (at + x.length > pos) out.add(at >= pos ? x : x.sublist(pos - at));
      at += x.length;
    }
    return out.takeBytes();
  }
}

/// One film in two qualities, cut in the same places: the player reads the [light] one's list and
/// gets each piece in the quality the line carries.
class _Auto {
  _Auto(this.list, this.low, this.starts, this.light, this.best) : index = {for (final (i, u) in low.indexed) u: i};
  final String list;
  final List<String> low;
  final List<double> starts;
  final int light, best;
  final Map<String, int> index;
  final pilot = QualityPilot();

  /// The better quality's pieces, once their list is here.
  List<String>? high;

  /// The player can't take a change: the better quality only.
  bool alone = false;

  /// Where the picture is.
  Duration at = Duration.zero;

  /// The quality each piece begins and ends in (true: the better one); the ones given to the player.
  final begins = <int, bool>{}, ends = <int, bool>{};
  final sent = <int>{};

  bool changes(int n) => begins[n] != null && (begins[n] != ends[n] || ends[n - 1] != null && ends[n - 1] != begins[n]);

  void forget(bool Function(int) held) {
    begins.removeWhere((i, _) => !held(i));
    ends.removeWhere((i, _) => !held(i));
    sent.removeWhere((i) => !held(i));
  }
}

class _File {
  _File(this.url);
  final String url;

  /// The server the storage sent us to for this file.
  Uri? at;
  Uint8List? head;
  int total = 0;
}

/// One open connection, in an HttpClient of its own.
class _Line {
  _Line(Socket s) {
    var used = false;
    client
      ..autoUncompress = false
      ..maxConnectionsPerHost = 1
      ..idleTimeout = const Duration(seconds: 55)
      ..connectionFactory = (_, _, _) async {
        // Its connection was closed: this line is over (a new one is dialled in short tries).
        if (used) throw const SocketException('line closed');
        used = true;
        return ConnectionTask.fromSocket(Future.value(s), s.destroy);
      };
  }
  final client = HttpClient();
}

/// The connections to one server: two at most, dialled in short tries.
class _Host {
  _Host(this.uri, this.dialer);
  final Uri uri;
  final Future<Socket> Function(String host, int port, bool tls)? Function() dialer;

  static const _most = 2;

  /// How long an answer may take to begin. A server that has answered in half a second and now says
  /// nothing is asked again soon: HDRezka's took a question in and kept the picture still for 12 s
  /// (01.01.2027). On a slow line, where answers take long, all 12 s are given.
  Duration get patience => _usual == null ? const Duration(seconds: 12) : Duration(milliseconds: (_usual!.inMilliseconds * 8).clamp(4000, 12000));
  Duration? _usual;
  void answered(Duration took) => _usual = _usual == null || took > _usual! ? took : (_usual! * 3 + took) ~/ 4;

  final _free = <_Line>[];
  final _waiting = <Completer<_Line>>[];
  var _open = 0;
  bool _dialing = false;

  /// A line to read by: a free one, or the first to be freed or opened before [until].
  Future<_Line> take(DateTime until, bool Function()? gone) async {
    if (_free.isNotEmpty) return _free.removeLast();
    final c = Completer<_Line>();
    _waiting.add(c);
    unawaited(_dial());
    while (!c.isCompleted) {
      if (DateTime.now().isAfter(until) || (gone?.call() ?? false)) {
        _waiting.remove(c);
        throw TimeoutException('${uri.host} не отвечает');
      }
      await Future.any([c.future, Future<void>.delayed(const Duration(milliseconds: 500))]);
      if (!c.isCompleted) unawaited(_dial());
    }
    return c.future;
  }

  void give(_Line l, bool good) {
    if (!good) {
      _open--;
      l.client.close(force: true);
      return;
    }
    _hand(l);
  }

  void _hand(_Line l) {
    if (_waiting.isNotEmpty) {
      _waiting.removeLast().complete(l); // the latest asked: a jump goes before reading ahead
    } else {
      _free.add(l);
    }
  }

  /// Short tries one after another: a connection that is going to be taken is taken within a second.
  /// On a slow line (a VPN of 115 KB/s, 26.12) the tries themselves fill it: a dozen at once needed
  /// 5-7 s each, all were cut off at 4 s and KINOGO never opened. So few at a time, and every other
  /// one has long enough for such a line.
  Future<void> _dial() async {
    if (_dialing || _open >= _most) return;
    _dialing = true;
    final began = DateTime.now();
    var tries = 0;
    var won = false;
    var flying = 0;
    try {
      while (!won && _waiting.isNotEmpty) {
        if (flying >= 4) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          continue;
        }
        tries++;
        flying++;
        unawaited(_connect(Duration(seconds: tries.isOdd ? 12 : 4)).then((s) {
          if (_open >= _most) return s.destroy();
          _open++;
          if (!won) Diag.log('kinoton', 'line', {'host': uri.host, 'tries': tries, 'ms': Diag.ms(began)});
          won = true;
          _hand(_Line(s));
        }, onError: (Object _) {}).whenComplete(() => flying--));
        for (var i = 0; i < 7 && !won; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    } finally {
      _dialing = false;
    }
  }

  Future<Socket> _connect(Duration limit) async {
    final tls = uri.scheme == 'https';
    final own = dialer();
    if (own != null) return own(uri.host, uri.port, tls);
    final Socket s;
    if (tls && SiteRelay.shared.routes(uri.host)) {
      s = await SiteRelay.shared.connect(uri.host, uri.port);
    } else {
      s = await Socket.connect((await Dns.lookup(uri.host, v4: true)).first, uri.port, timeout: limit);
    }
    if (!tls) return s;
    return SecureSocket.secure(s, host: uri.host).timeout(limit, onTimeout: () {
      s.destroy();
      throw const SocketException('TLS timed out');
    });
  }
}
