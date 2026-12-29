import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:spot/desktop.dart';

void main() {
  test('the header takes the colour covering the most of the cover', () async {
    final dir = Directory.systemTemp.createTempSync('spot-color');
    addTearDown(() => dir.deleteSync(recursive: true));

    // Mostly dull blue, with a smaller patch of much brighter red.
    final art = img.Image(width: 100, height: 100);
    img.fill(art, color: img.ColorRgb8(40, 60, 100));
    img.fillRect(
      art,
      x1: 0,
      y1: 0,
      x2: 99,
      y2: 29,
      color: img.ColorRgb8(255, 0, 0),
    );
    final file = File('${dir.path}/cover')
      ..writeAsBytesSync(img.encodePng(art));

    expect(await mostCommonColor([file.path]), 0xFF283C64);
    expect(await mostCommonColor(['${dir.path}/missing']), null);
  });
}
