import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kinolet/ui/widgets.dart';

void main() {
  test('a broken connection is tried again, a missing picture is not', () {
    expect(NetImage.again(const SocketException('x'), 0), const Duration(seconds: 3));
    expect(NetImage.again(const SocketException('x'), 9), const Duration(seconds: 45));
    expect(NetImage.again(const SocketException('x'), 20), null);
    expect(NetImage.again(NetworkImageLoadException(statusCode: 404, uri: Uri()), 0), null);
    expect(NetImage.again(NetworkImageLoadException(statusCode: 502, uri: Uri()), 0), isNotNull);
  });

  testWidgets('a picture that failed comes by itself once the server answers', (t) async {
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
    var asked = 0;
    late HttpServer server;
    await t.runAsync(() => HttpOverrides.runWithHttpOverrides(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((r) {
            asked++;
            if (asked == 1) {
              r.response.statusCode = 502;
            } else {
              r.response.add(png);
            }
            r.response.close();
          });
        }, _Real()));
    debugNetworkImageHttpClientProvider = () => _Real().createHttpClient(null);
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 40)));
        await t.pump();
      }
    }

    await t.pumpWidget(MaterialApp(home: SizedBox(width: 50, height: 50, child: NetImage('http://127.0.0.1:${server.port}/a.png'))));
    await settle();
    expect(asked, 1);
    expect(t.widgetList<RawImage>(find.byType(RawImage)).where((i) => i.image != null), isEmpty);
    await t.pump(const Duration(seconds: 4));
    await settle();
    expect(asked, 2);
    expect(t.widgetList<RawImage>(find.byType(RawImage)).where((i) => i.image != null), hasLength(1));
    await t.pump(const Duration(seconds: 16)); // the kept-alive connections run out
    debugNetworkImageHttpClientProvider = null;
    await t.runAsync(() => server.close(force: true));
  });

  for (final (name, answer, side) in <(String, void Function(HttpRequest, List<int>), int)>[
    ('the sharp picture is taken', (r, png) => (r.response..add(png)).close(), 2),
    ("a missing sharp picture gives way to the site's", (r, _) => (r.response..statusCode = 404).close(), 1),
    ("a silent server of sharp pictures gives way to the site's", (_, _) {}, 1),
  ]) {
    testWidgets(name, (t) async {
      final server = await _serve(t, answer);
      debugNetworkImageHttpClientProvider = () => _Real().createHttpClient(null);
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await t.runAsync(() => Future.delayed(const Duration(milliseconds: 40)));
          await t.pump();
        }
      }

      final at = 'http://127.0.0.1:${server.port}';
      await t.pumpWidget(MaterialApp(
          home: Center(child: SizedBox(width: 50, height: 50, child: NetImage('$at/own.png', sharp: '$at/sharp.png')))));
      await settle();
      await t.pump(const Duration(seconds: 7));
      await settle();
      expect(t.widget<RawImage>(find.byType(RawImage)).image?.width, side);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 16));
      debugNetworkImageHttpClientProvider = null;
      await t.runAsync(() => server.close(force: true));
    });
  }
}

/// A server with pictures of two sizes: /sharp.png is 2×2, unless it fails or keeps silent; /own.png is 1×1.
Future<HttpServer> _serve(WidgetTester t, void Function(HttpRequest r, List<int> png) sharp) async {
  Future<List<int>> png(int side) async {
    final to = ui.PictureRecorder();
    Canvas(to).drawColor(Colors.red, BlendMode.src);
    final image = await to.endRecording().toImage(side, side);
    return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  }

  late HttpServer server;
  await t.runAsync(() => HttpOverrides.runWithHttpOverrides(() async {
        final small = await png(1), large = await png(2);
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((r) {
          if (r.uri.path == '/sharp.png') return sharp(r, large);
          r.response
            ..add(small)
            ..close();
        });
      }, _Real()));
  return server;
}

class _Real extends HttpOverrides {}
