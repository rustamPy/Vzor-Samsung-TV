import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../core/models.dart';
import 'theme.dart';
import 'widgets.dart';

/// What the cards are doing.
enum DeckMode {
  /// A hand holds the liked titles in a fan.
  fan,

  /// Two hands shuffle until [Deck.five] are there, then deal them.
  shuffle,

  /// Nothing on screen.
  away,
}

/// Where a card or a hand is, in the 1600×900 of the stage. [flip]: 0 the face, 180 the back.
class _Pose {
  const _Pose(this.x, this.y, {this.turn = 0, this.flip = 0, this.size = 1, this.z = 0, this.seen = 1});
  final double x, y, turn, flip, size, z, seen;

  _Pose at({double? x, double? y, double? turn, double? flip, double? z}) =>
      _Pose(x ?? this.x, y ?? this.y, turn: turn ?? this.turn, flip: flip ?? this.flip, size: size, z: z ?? this.z, seen: seen);

  static _Pose mix(_Pose a, _Pose b, double k) {
    double m(double p, double q) => p + (q - p) * k;
    return _Pose(m(a.x, b.x), m(a.y, b.y),
        turn: m(a.turn, b.turn), flip: m(a.flip, b.flip), size: m(a.size, b.size), z: m(a.z, b.z), seen: m(a.seen, b.seen));
  }
}

/// Two huge orange hands and a deck of film cards: the loading screen of "Что посмотреть". They riffle
/// the deck, square it, let it fly from hand to hand, and deal the five chosen, the best one last.
/// Every card and hand is painted once and then only moved ([Flow]), so a TV keeps up.
class Deck extends StatefulWidget {
  const Deck({super.key, required this.mode, this.liked = const [], this.five, this.still = false, this.deals = true, this.onCount, this.onShown, this.onDone});
  final DeckMode mode;

  /// Seen in the fan, and flying by while the cards are shuffled.
  final List<MediaItem> liked;

  /// The chosen, the best one first; null while they are being looked for.
  final List<MediaItem>? five;

  /// No motion: a weak TV, or asked for in the system.
  final bool still;

  /// The chosen go to their places on the stage; else the deck is just put away.
  final bool deals;

  /// The place being dealt now, 5 to 1.
  final ValueChanged<int>? onCount;

  /// The best one goes to its place: time for the words around it.
  final VoidCallback? onShown;
  final VoidCallback? onDone;

  /// Where the card of place [n] ends: its middle and its size (the card itself is 240×360).
  static (Offset, double) place(int n) => n == 1 ? (const Offset(520, 318), 1.4) : (Offset(262.0 + (n - 2) * 366, 722), .58);

  @override
  State<Deck> createState() => _DeckState();
}

class _DeckState extends State<Deck> with SingleTickerProviderStateMixin {
  static const _count = 16;

  // ms: one turn of the shuffle and its parts; a card of the deal.
  static const _turn = 3900.0, _step = 430.0;

  static const _leftOff = _Pose(-700, 1300, turn: -10), _rightOff = _Pose(2300, 1300, turn: 10);
  static const _left0 = _Pose(530, 520, turn: -10), _right0 = _Pose(1070, 520, turn: 10);
  static const _leftPile = _Pose(754, 540), _rightPile = _Pose(846, 540);
  static const _leftWide = _Pose(420, 590, turn: -14), _rightWide = _Pose(1180, 560, turn: 12);

  late final Ticker _ticker = createTicker(_tick);
  final _moved = ValueNotifier(0);
  final _cards = List.filled(_count, const _Pose(800, 1300, flip: 180));
  _Pose _left = _leftOff, _right = _rightOff;

  /// What goes on now: given its time in ms, false when it is over.
  bool Function(double ms)? _now;
  Duration _began = Duration.zero, _last = Duration.zero;
  List<MediaItem>? _dealt;

  @override
  void initState() {
    super.initState();
    _enter();
  }

  @override
  void didUpdateWidget(Deck old) {
    super.didUpdateWidget(old);
    if (old.mode != widget.mode) {
      _enter();
    } else if (widget.still && widget.mode == DeckMode.shuffle && widget.five != null && old.five == null) {
      // Never from inside a build.
      WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? _deal() : null);
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _moved.dispose();
    super.dispose();
  }

  void _tick(Duration t) {
    _last = t;
    final now = _now;
    if (now == null || !now((t - _began).inMicroseconds / 1000) && identical(now, _now)) {
      _now = null;
      _ticker.stop();
      _last = Duration.zero;
    }
    _moved.value++;
  }

  void _play(bool Function(double ms) what) {
    _now = what;
    _began = _last;
    if (!_ticker.isActive) {
      _began = _last = Duration.zero;
      _ticker.start();
    }
  }

  static double _ease(double k) => Curves.easeInOutCubic.transform(k.clamp(0.0, 1.0));

  /// All go from where they are to [cards], [left] and [right].
  void _glide(List<_Pose> cards, _Pose left, _Pose right, double ms, [VoidCallback? then]) {
    final from = [..._cards], l = _left, r = _right;
    void at(double k) {
      for (var i = 0; i < _count; i++) {
        final p = _Pose.mix(from[i], cards[i], k);
        _cards[i] = _Pose(p.x, p.y, turn: p.turn, flip: p.flip, size: p.size, seen: p.seen, z: cards[i].z);
      }
      _left = _Pose.mix(l, left, k);
      _right = _Pose.mix(r, right, k);
    }

    if (widget.still) {
      at(1);
      _now = null;
      _moved.value++;
      // Never from inside a build.
      if (then != null) {
        WidgetsBinding.instance
          ..addPostFrameCallback((_) => mounted ? then() : null)
          ..ensureVisualUpdate();
      }
      return;
    }
    _play((t) {
      at(_ease(t / ms));
      if (t < ms) return true;
      then?.call();
      return false;
    });
  }

  void _enter() {
    _dealt = null;
    switch (widget.mode) {
      case DeckMode.away:
        _glide([for (final c in _cards) c.at(y: 1400)], _leftOff, _rightOff, 400);
      case DeckMode.fan:
        final n = min(5, widget.liked.length);
        _glide([
          for (var i = 0; i < _count; i++)
            if (i < n)
              _Pose(1265 + (i - (n - 1) / 2) * 66, 410 + (i - (n - 1) / 2).abs() * 20, turn: (i - (n - 1) / 2) * 11, z: i.toDouble())
            else if (n == 0 && i < 5)
              _Pose(1265 + (i - 2) * 66, 410 + (i - 2).abs() * 20, turn: (i - 2) * 11, flip: 180, z: i.toDouble())
            else
              const _Pose(1290, 470, turn: 6, flip: 180, z: -1, seen: 0),
        ], _leftOff, const _Pose(1430, 640, turn: 10, size: .95), 600);
      case DeckMode.shuffle:
        if (widget.still) {
          _glide([for (var i = 0; i < _count; i++) _pack(const _Pose(800, 540), i)], _leftPile, _rightPile, 1,
              () => widget.five != null ? _deal() : null);
        } else {
          _glide([for (var i = 0; i < _count; i++) _shuffled(i, 0)], _left0, _right0, 600, _shuffle);
        }
    }
  }

  void _shuffle() => _play((t) {
        final at = t % _turn;
        // At the start of a turn or with the deck squared: the cards are never caught in the air.
        if (widget.five != null && (t >= _turn && at < 120 || at >= 1500 && at < 1700)) {
          _gather();
          return true;
        }
        _left = _leftAt(at);
        _right = _rightAt(at);
        for (var i = 0; i < _count; i++) {
          _cards[i] = _shuffled(i, at);
        }
        return true;
      });

  void _gather() {
    final low = widget.deals ? 720.0 : 540.0;
    _glide([for (var i = 0; i < _count; i++) _pack(_Pose(800, low), i)], _leftPile.at(y: low), _rightPile.at(y: low), 480, _deal);
  }

  static _Pose _pack(_Pose hand, int i) => _Pose(hand.x + (i - _count / 2) * 1.6, hand.y - (i - _count / 2) * 1.6, turn: hand.turn, flip: 180, z: i.toDouble());

  static _Pose _keys(double t, List<(double, _Pose)> keys) {
    var i = 0;
    while (i < keys.length - 2 && t > keys[i + 1].$1) {
      i++;
    }
    final (a, p) = keys[i];
    final (b, q) = keys[i + 1];
    return _Pose.mix(p, q, _ease((t - a) / (b - a)));
  }

  static _Pose _leftAt(double t) => _keys(t, [
        (0, _left0), (250, _left0.at(x: 590, turn: 10)), (1250, _left0.at(x: 590, turn: 6)), (1500, _leftPile), //
        (1700, _leftPile.at(y: 556)), (2100, _leftWide), (3250, _leftWide), (_turn, _left0),
      ]);
  static _Pose _rightAt(double t) => _keys(t, [
        (0, _right0), (250, _right0.at(x: 1010, turn: -10)), (1250, _right0.at(x: 1010, turn: -6)), (1500, _rightPile), //
        (1700, _rightPile.at(y: 556)), (2100, _rightWide), (3250, _rightWide), (_turn, _right0),
      ]);

  /// Card [i] at [t] ms of a turn: the halves fall into each other, are squared, fly over, are parted.
  static _Pose _shuffled(int i, double t) {
    final odd = i.isOdd, hand = odd ? _rightAt(t) : _leftAt(t);
    final pile = _Pose(800 + (i - _count / 2) * 1.2, 540 - i * 1.5, flip: 180, z: i + 20);
    if (t < 1500) {
      final k = _ease((t - 250 - i * 62) / 330), flat = 1 - ((t - 1250) / 250).clamp(0.0, 1.0);
      final p = _Pose.mix(_pack(hand, i), pile.at(turn: flat * (odd ? 7 : -7)), k);
      return p.at(y: p.y - sin(k * pi) * 120, z: k > .5 ? i + 20 : i.toDouble());
    }
    if (t < 1700) return pile.at(y: pile.y + hand.y - 540);
    if (t < 2100) return _Pose.mix(pile, _pack(_leftWide, i), _ease((t - 1700) / 400));
    final j = _count - 1 - i;
    if (t < 3250) {
      final k = ((t - 2100 - j * 44) / 480).clamp(0.0, 1.0), e = Curves.easeInOut.transform(k), up = sin(e * pi);
      final p = _Pose.mix(_pack(_leftWide, i), _pack(_rightWide, j), e);
      return p.at(y: p.y - up * 190, turn: p.turn - up * 18, flip: 180 + 360 * e, z: k > 0 && k < 1 ? 40.0 + j : p.z);
    }
    return _Pose.mix(_pack(_rightWide, j), _pack(hand, i), odd ? 1 : _ease((t - 3250) / 650));
  }

  /// The last cards of the deck are the chosen: the fifth goes first, the best one last.
  void _deal() {
    final five = widget.five!;
    setState(() => _dealt = five);
    _Pose end(int i) {
      final n = _count - i;
      if (n > five.length) return const _Pose(800, 1500, flip: 180);
      final (at, size) = Deck.place(n);
      return _Pose(at.dx, at.dy, turn: n == 1 ? -2 : 0, size: size, z: n == 1 ? 60 : 50.0 + n);
    }

    if (widget.still || !widget.deals) {
      widget.onShown?.call();
      _glide([for (var i = 0; i < _count; i++) widget.deals ? end(i) : _cards[i].at(y: 1500)], _leftOff, _rightOff, 420, widget.onDone);
      return;
    }
    final from = [..._cards], l = _left, r = _right, n = five.length, hit = <int>{};
    final before = _step * (n - 1); // ms until the best one
    var shown = false;
    _play((t) {
      var over = true;
      for (var p = n; p >= 1; p--) {
        final i = _count - p, at = t - (n - p) * _step - (p == 1 ? 200 : 0);
        if (at < 0) {
          over = false;
          continue;
        }
        if (hit.add(p)) widget.onCount?.call(p);
        if (p == 1) {
          const big = _Pose(800, 430, size: 1.9, z: 90);
          final down = _ease((at - 750) / 480);
          _cards[i] = (down > 0 ? _Pose.mix(big, end(i), down) : _Pose.mix(from[i], big, _ease(at / 520))).at(z: 90);
          if (at < 1230) over = false;
          if (at >= 750 && !shown) {
            shown = true;
            widget.onShown?.call();
          }
        } else {
          final k = _ease(at / 520), c = _Pose.mix(from[i], end(i), k);
          _cards[i] = c.at(y: c.y - sin(k * pi) * 90, z: 70.0 + p);
          if (k < 1) over = false;
        }
      }
      // The right hand throws each card, then both go and take the rest of the deck along.
      final flick = t < before ? sin(t % _step / _step * pi) : 0.0, out = _ease((t - before - 250) / 600);
      _left = _Pose.mix(l, _leftOff, out);
      _right = _Pose.mix(r.at(x: r.x + flick * 120, y: r.y - flick * 36, turn: flick * 10), _rightOff, out);
      for (var i = 0; i < _count - n; i++) {
        _cards[i] = from[i].at(y: from[i].y + out * 900);
      }
      if (over) widget.onDone?.call();
      return !over;
    });
  }

  MediaItem? _face(int i) {
    final d = _dealt ?? widget.five, n = _count - i;
    if (d != null && n <= d.length) return d[n - 1];
    return widget.liked.isEmpty ? null : widget.liked[i % widget.liked.length];
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: ExcludeFocus(
          child: ExcludeSemantics(
            child: Flow(
              clipBehavior: Clip.none,
              delegate: _Mover(this),
              children: [
                for (var i = 0; i < _count; i++) ...[
                  if (_face(i) case final m?) PosterFace(m, key: ValueKey('$i ${m.url}')) else const _Back(),
                  const _Back(),
                ],
                const CustomPaint(painter: HandPainter()),
                const CustomPaint(painter: HandPainter()),
              ],
            ),
          ),
        ),
      );
}

class _Mover extends FlowDelegate {
  _Mover(this.deck) : super(repaint: deck._moved);
  final _DeckState deck;

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) => BoxConstraints.tight(const Size(240, 360));

  @override
  void paintChildren(FlowPaintingContext context) {
    final order = [for (var i = 0; i < _DeckState._count; i++) i]..sort((a, b) {
        final z = deck._cards[a].z.compareTo(deck._cards[b].z);
        return z != 0 ? z : a - b;
      });
    for (final i in order) {
      final p = deck._cards[i];
      if (p.seen <= 0 || p.y > 1150) continue;
      final side = cos(p.flip * pi / 180);
      // Edge on, a card has no width at all.
      if (side.abs() < .02) continue;
      final m = Matrix4.translationValues(p.x, p.y, 0)
        ..rotateZ(p.turn * pi / 180)
        ..scaleByDouble(p.size * side.abs(), p.size, 1, 1)
        ..translateByDouble(-120, -180, 0, 1);
      context.paintChild(i * 2 + (side > 0 ? 0 : 1), transform: m, opacity: p.seen);
    }
    for (final (n, p) in [deck._left, deck._right].indexed) {
      if (p.y > 1250) continue;
      final m = Matrix4.translationValues(p.x, p.y, 0)
        ..scaleByDouble(n == 0 ? -1 : 1, 1, 1, 1)
        ..rotateZ((n == 0 ? -p.turn : p.turn) * pi / 180)
        ..scaleByDouble(p.size, p.size, 1, 1);
      context.paintChild(_DeckState._count * 2 + n, transform: m);
    }
  }

  @override
  bool shouldRepaint(_Mover old) => old.deck != deck;
}

/// The back of a card: Kinolet's "K" on dark stripes.
class _Back extends StatelessWidget {
  const _Back();

  @override
  Widget build(BuildContext context) => const CustomPaint(painter: _BackPainter());
}

class _BackPainter extends CustomPainter {
  const _BackPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final all = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(16));
    canvas.drawRRect(all, Paint()..color = K.screen);
    final inner = RRect.fromRectAndRadius((Offset.zero & size).deflate(12), const Radius.circular(8));
    canvas
      ..save()
      ..clipRRect(inner)
      ..drawPaint(Paint()..color = K.slate);
    final stripe = Paint()
      ..color = const Color(0xFF252C40)
      ..strokeWidth = 12;
    for (var x = -size.height; x < size.width; x += 34) {
      canvas.drawLine(Offset(x, size.height), Offset(x + size.height, 0), stripe);
    }
    canvas
      ..translate(size.width / 2 - 46, size.height / 2 - 34)
      ..scale(92 / 60)
      ..drawPath(
          Path()
            ..moveTo(8, 4)
            ..lineTo(19, 4)
            ..lineTo(16, 19)
            ..quadraticBezierTo(30, 4, 58, 0)
            ..quadraticBezierTo(50, 20, 27, 23)
            ..lineTo(43, 43)
            ..lineTo(29, 43)
            ..lineTo(15, 27)
            ..lineTo(12, 43)
            ..lineTo(1, 43)
            ..close(),
          Paint()..color = HandPainter.skin)
      ..restore()
      ..drawRRect(
          all.deflate(.5),
          Paint()
            ..color = const Color(0x55000000)
            ..style = PaintingStyle.stroke);
  }

  @override
  bool shouldRepaint(_BackPainter old) => false;
}

/// The right hand: fingers over the edge of a card whose middle is at 0,0, the thumb above, the arm
/// out of the lower corner. The left one is its mirror.
class HandPainter extends CustomPainter {
  const HandPainter();
  static const skin = Color(0xFFFF7A1A), _dark = Color(0xFF7A2A05);

  // Where each finger is and how far it reaches.
  static const _fingers = [(-84.0, 26.0), (-12.0, 4.0), (60.0, 18.0), (128.0, 52.0)];

  @override
  void paint(Canvas canvas, Size size) {
    Paint line(Color c, double w) => Paint()
      ..color = c
      ..style = PaintingStyle.stroke
      ..strokeWidth = w
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    Paint fill(Color c) => Paint()..color = c;
    void box(double x, double y, double w, double h, double r, Color c) =>
        canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(x, y, w, h), Radius.circular(r)), fill(c));

    canvas
      ..save()
      ..translate(470, 226)
      ..rotate(48 * pi / 180);
    box(70, -132, 1300, 264, 0, const Color(0xFF2A3350));
    canvas
      ..drawLine(const Offset(130, -60), const Offset(1300, -60), line(K.slate, 8))
      ..drawLine(const Offset(130, 50), const Offset(1300, 50), line(K.slate, 8));
    box(-6, -146, 112, 292, 34, K.screen);
    canvas
      ..drawCircle(const Offset(52, 92), 15, fill(K.amber))
      ..restore();

    final thumb = Path()
      ..moveTo(300, -70)
      ..quadraticBezierTo(226, -150, 104, -166);
    void digits(Color c, double w) {
      for (final (y, x) in _fingers) {
        canvas.drawPath(
            Path()
              ..moveTo(230, y + 4)
              ..quadraticBezierTo(140, y - 10, x, y),
            line(c, w));
      }
      canvas.drawPath(thumb, line(c, w + 8));
    }

    final palm = Path()
      ..moveTo(200, -116)
      ..cubicTo(280, -150, 380, -110, 430, -30)
      ..lineTo(570, 160)
      ..lineTo(400, 312)
      ..lineTo(300, 214)
      ..cubicTo(262, 176, 226, 162, 200, 158)
      ..close();
    digits(_dark, 76);
    canvas
      ..drawPath(palm, fill(skin))
      ..drawPath(palm, line(_dark, 10));
    digits(skin, 62);

    const light = Color(0xFFFFA552), nail = Color(0xFFFFD9B0);
    for (final (y, x) in _fingers) {
      canvas.drawLine(Offset(x + 62, y - 17), Offset(x + 128, y - 17), line(light, 9));
      box(x - 20, y - 17, 42, 34, 15, nail);
    }
    canvas
      ..drawPath(
          Path()
            ..moveTo(330, -84)
            ..quadraticBezierTo(392, -50, 424, 0),
          line(light, 9))
      ..save()
      ..translate(108, -166)
      ..rotate(10 * pi / 180);
    box(-24, -20, 48, 38, 17, nail);
    canvas.restore();
    for (final (x, y) in [(254.0, -66.0), (250.0, 6.0), (252.0, 76.0)]) {
      canvas.drawPath(
          Path()
            ..moveTo(x, y)
            ..quadraticBezierTo(x + 14, y + 13, x + 9, y + 28),
          line(const Color(0xFFC9500B), 6));
    }
  }

  @override
  bool shouldRepaint(HandPainter old) => false;
}
