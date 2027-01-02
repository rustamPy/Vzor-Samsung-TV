import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'detail_cache.dart';
import 'diag.dart';
import 'models.dart';
import 'net.dart';
import 'pictures.dart';

/// IMDb's ratings for the cards. The sites' lists don't have them, and opening every title's page for
/// one made Kinogo check for robots: so a title is found at IMDb by its name and year, and its rating
/// taken from Cinemeta, an open base of films. Asked for the cards on screen only, and kept.
class Imdb extends ChangeNotifier {
  Imdb._();
  static final shared = Imdb._();

  static const _key = 'imdb.known', _max = 5000, _lanes = 3;
  static const _keptFor = Duration(days: 30), _noneFor = Duration(days: 3);

  SharedPreferences? _p;

  /// By the title's site and number: the rating (empty: none found) and when it was read, in hours
  /// since 1970.
  final _known = <String, (String, int)>{};

  Future<void> load() async {
    _p = await SharedPreferences.getInstance();
    try {
      for (final e in (jsonDecode(_p!.getString(_key) ?? '{}') as Map).entries) {
        final [r as String, at as int] = e.value as List;
        _known['${e.key}'] = (r, at);
      }
    } catch (_) {}
  }

  static String _id(String url) {
    final u = Uri.tryParse(url), n = RegExp(r'/(\d+)-[^/]*$').firstMatch(url)?[1];
    return n == null || u == null ? url : '${u.host.startsWith('rezka') ? 'r' : 'k'}$n';
  }

  static int get _now => DateTime.now().millisecondsSinceEpoch ~/ Duration.millisecondsPerHour;

  /// The rating of the title at [url], empty when it has none or it is not known yet.
  String of(String url) {
    final r = _known[_id(url)]?.$1 ?? '';
    return r.isNotEmpty ? r : DetailCache.get(url)?.imdb ?? '';
  }

  bool _old(String url) {
    final v = _known[_id(url)];
    return v == null || _now - v.$2 > (v.$1.isEmpty ? _noneFor : _keptFor).inHours;
  }

  void note(String url, String rating) {
    if (url.isEmpty) return;
    final r = (double.tryParse(rating.replaceAll(',', '.')) ?? 0) > 0 ? rating.replaceAll(',', '.') : '';
    final id = _id(url), was = _known.remove(id);
    _known[id] = (r, _now);
    while (_known.length > _max) {
      _known.remove(_known.keys.first);
    }
    if ((was?.$1 ?? '') != r) notifyListeners();
    if (_p == null) return;
    _save ??= Timer(const Duration(seconds: 3), () {
      _save = null;
      _p?.setString(_key, jsonEncode({for (final e in _known.entries) e.key: [e.value.$1, e.value.$2]}));
    });
  }

  Timer? _save;

  // ---- asking

  static Future<String> _ask(MediaItem m) async {
    final found = await Pictures.imdb(m.title, m.year);
    if (found == null) return '';
    final r = await Net.get('https://v3-cinemeta.strem.io/meta/${found.series ? 'series' : 'movie'}/${found.id}.json',
        timeout: const Duration(seconds: 8));
    if (r.status == 404) return '';
    if (r.status != 200) throw 'HTTP ${r.status}';
    return '${((jsonDecode(r.body) as Map)['meta'] as Map?)?['imdbRating'] ?? ''}';
  }

  /// A title's rating, empty when there is none. Another one in tests.
  @visibleForTesting
  Future<String> Function(MediaItem m) look = _ask;

  /// A film is playing: the line and the little memory of a TV are its own.
  bool Function() busy = () => false;

  /// The cards on screen that wait, and how many show the same title.
  final _wanted = <String, (MediaItem, int)>{};
  final _asked = <String, Future<void>>{};
  Timer? _next;
  int _failed = 0;

  /// Nothing is asked until then, whatever comes on screen: the line or the base is down.
  DateTime _rest = DateTime(0);

  Future<void> _get(MediaItem m) => _asked[m.url] ??= () async {
        try {
          note(m.url, await look(m));
          _failed = 0;
        } catch (e) {
          if (_failed > 14) _failed = 14;
          _rest = DateTime.now().add(Duration(seconds: 20 * ++_failed));
          Diag.log('imdb', 'failed', {'left': _wanted.length, 'error': '$e'});
        }
        _asked.remove(m.url);
      }();

  /// The ratings of [items] now, before the cards' turn; those not there in [patience] come later.
  Future<void> hurry(Iterable<MediaItem> items, {Duration patience = const Duration(seconds: 4)}) =>
      Future.wait([for (final m in items) if (m.url.isNotEmpty && _old(m.url)) _get(m)]).timeout(patience, onTimeout: () => const []);

  /// A card with [m] came on screen.
  void want(MediaItem m) {
    if (m.url.isEmpty || m.title.isEmpty || !_old(m.url)) return;
    _wanted[m.url] = (m, (_wanted[m.url]?.$2 ?? 0) + 1);
    _plan();
  }

  /// It left the screen: what was scrolled past is not asked for.
  void leave(MediaItem m) {
    final w = _wanted[m.url];
    if (w == null) return;
    w.$2 > 1 ? _wanted[m.url] = (w.$1, w.$2 - 1) : _wanted.remove(m.url);
    if (_wanted.isNotEmpty) return;
    _next?.cancel();
    _next = null;
  }

  void _plan() {
    if (_next != null || _wanted.isEmpty || _asked.length >= _lanes) return;
    final wait = busy() ? const Duration(seconds: 5) : _rest.difference(DateTime.now());
    // A moment first: cards that only fly by are gone by then.
    const least = Duration(milliseconds: 250);
    _next = Timer(wait > least ? wait : least, () {
      _next = null;
      if (busy()) return _plan();
      while (_wanted.isNotEmpty && _asked.length < _lanes) {
        final m = _wanted.remove(_wanted.keys.first)!.$1;
        if (_old(m.url)) unawaited(_get(m).whenComplete(_plan));
      }
    });
  }
}
