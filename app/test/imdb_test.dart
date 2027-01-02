import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinolet/core/imdb.dart';
import 'package:kinolet/core/models.dart';

MediaItem film(int n) => MediaItem(url: 'https://site.example/$n-film.html', title: 'Фильм $n', year: '2015');

void main() {
  final imdb = Imdb.shared;
  late List<String> asked;
  setUp(() {
    asked = [];
    imdb
      ..busy = (() => false)
      ..look = (m) async {
        asked.add(m.title);
        return '7.4';
      };
  });

  test('the cards on screen are asked for once; those that left are not', () {
    fakeAsync((t) {
      imdb
        ..want(film(1))
        ..want(film(2))
        ..want(film(1)) // the same title in another row
        ..want(film(3))
        ..leave(film(3));
      t.elapse(const Duration(seconds: 5));
      expect(asked, ['Фильм 1', 'Фильм 2']);
      expect([imdb.of(film(1).url), imdb.of(film(3).url)], ['7.4', '']);
      imdb.want(film(1));
      t.elapse(const Duration(seconds: 5));
      expect(asked, hasLength(2));
      expect(t.pendingTimers, isEmpty);
    });
  });

  test('nothing is asked while a film plays, or after the last card left', () {
    fakeAsync((t) {
      imdb
        ..busy = (() => true)
        ..want(film(11));
      t.elapse(const Duration(minutes: 1));
      expect(asked, isEmpty);
      imdb.leave(film(11));
      expect(t.pendingTimers, isEmpty);
    });
  });

  test('the five are asked for at once, and a silent base keeps nobody waiting', () {
    fakeAsync((t) {
      var done = false;
      imdb.hurry([for (var i = 21; i < 26; i++) film(i)]).then((_) => done = true);
      t.flushMicrotasks();
      expect([asked.length, done], [5, true]);
      done = false;
      imdb
        ..look = ((_) => Future.delayed(const Duration(minutes: 1), () => '8.0'))
        ..hurry([film(26)]).then((_) => done = true);
      t.elapse(const Duration(seconds: 5));
      expect(done, isTrue);
      t.elapse(const Duration(minutes: 1));
      expect(imdb.of(film(26).url), '8.0'); // later, but not lost
    });
  });

  test('a failure is not taken for "no rating", and gives the base a rest', () {
    fakeAsync((t) {
      imdb
        ..look = ((m) async {
          asked.add(m.title);
          throw Exception('down');
        })
        ..want(film(31));
      t.elapse(const Duration(seconds: 2));
      imdb.want(film(32));
      t.elapse(const Duration(seconds: 10));
      expect(asked, ['Фильм 31']);
      t.elapse(const Duration(seconds: 30));
      expect(asked, ['Фильм 31', 'Фильм 32']);
    });
  });
}
